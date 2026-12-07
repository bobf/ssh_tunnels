# frozen_string_literal: true

module SshTunnels
  # rubocop:disable Metrics/ClassLength
  # SSH Tunnel
  #
  # Each connection runs entirely in its own background thread: the session is
  # started, forwarded, run and closed there, so a slow or unreachable gateway
  # never blocks the user interface. The thread works from a copy of the
  # settings taken when it starts, so a configuration reload cannot change the
  # port it releases. Every call to #open starts a new generation; a thread
  # from an earlier generation (a cancelled connection attempt still waiting
  # for the gateway, for example) finishes quietly without touching the
  # tunnel's state.
  #
  # A connection that fails or drops with a network error is retried in the
  # same thread, waiting longer after each failure in a row. Errors that a
  # retry cannot fix, such as a rejected key or a changed host key, end the
  # connection instead.
  class Tunnel
    CONNECT_TIMEOUT = 10
    RETRY_DELAY = 2
    RETRY_MAX_DELAY = 60
    RETRY_ERRORS = [
      SystemCallError, SocketError, IOError, Net::SSH::Disconnect, Net::SSH::ConnectionTimeout
    ].freeze

    attr_reader :name, :error, :config, :gateway

    # Merges freshly-loaded tunnels into the current list. Tunnels that share a
    # name keep their existing object (and therefore any live connection) and
    # receive the new settings via #update. Tunnels no longer present in the
    # configuration are dropped if inactive, or kept and flagged as removed
    # while still connected so a file edit never interrupts a live session.
    def self.reconcile(current, incoming)
      existing = current.to_h { |tunnel| [tunnel.name, tunnel] }
      merged = incoming.map do |tunnel|
        match = existing.delete(tunnel.name)
        next tunnel if match.nil?

        match.update(tunnel.config, tunnel.gateway)
        match
      end
      merged + existing.values.select(&:active?).each(&:remove)
    end

    def initialize(name, user, config, gateway, passphrase)
      @name = name
      @user = user
      @config = config
      @passphrase = passphrase
      @gateway = gateway
      @active = false
      @generation = 0
      @mutex = Mutex.new
      @pending = nil
      @removed = false
    end

    def to_s
      base = if local_host
               "#{local_host}:#{local_port}:#{remote_host}:#{remote_port}"
             else
               "#{local_port}:#{remote_host}:#{remote_port}"
             end
      return base unless @error

      "#{base} (#{@error})"
    end

    # Called on configuration reload. Inactive tunnels take the new settings
    # immediately; active tunnels keep running on their current settings and
    # apply the new ones when next disconnected.
    def update(config, gateway)
      @removed = false
      if config == @config && gateway == @gateway
        @pending = nil
      elsif active?
        @pending = [config, gateway]
      else
        apply(config, gateway)
      end
    end

    # A removed tunnel that is not connected (one waiting to retry, say) stops
    # straight away rather than waiting to be disconnected by hand.
    def remove
      @removed = true
      disconnect unless @connected
    end

    def removed?
      @removed
    end

    def changed?
      !@pending.nil?
    end

    def toggle
      active? ? disconnect : open
    end

    # Starts connecting in the background and returns straight away. Errors
    # are recorded in #error rather than raised.
    def open
      @mutex.synchronize do
        apply_pending
        @error = nil
        @connected = false
        @active = true
        @failures = 0
        @retry_at = nil
        @generation += 1
        @thread = Thread.new(@generation) { |generation| work(generation) }
      end
    end

    # True from #open until the tunnel is disconnected or its connection ends,
    # including while the connection is still being made.
    def active?
      @active && @thread&.alive?
    end

    def connecting?
      active? && !@connected && @retry_at.nil?
    end

    def retrying?
      active? && !@retry_at.nil?
    end

    # Whole seconds until the next connection attempt, while retrying.
    def retry_in
      retry_at = @retry_at
      return nil if retry_at.nil?

      [(retry_at - now).ceil, 0].max
    end

    # Failed attempts in a row since the tunnel was last connected.
    def failures
      @failures.to_i
    end

    # Asks the connection to stop without waiting for it. A connection still
    # waiting for the gateway closes once the attempt ends.
    def disconnect
      @mutex.synchronize do
        @active = false
        @connected = false
        @retry_at = nil
        apply_pending
      end
    end

    # Disconnects and waits for the connection to close.
    def shutdown
      disconnect
      @thread&.join
      @thread = nil
    end

    private

    def apply_pending
      apply(*@pending) unless @pending.nil?
    end

    def apply(config, gateway)
      @config = config
      @gateway = gateway
      @pending = nil
      @error = nil
    end

    def current?(generation)
      @active && @generation == generation
    end

    # Runs in the background thread, connecting again after each retryable
    # failure until the tunnel is disconnected or a failure cannot be retried.
    def work(generation)
      while (settings = next_settings(generation))
        error = attempt(generation, *settings)
        break unless retry?(generation, error)

        wait_to_retry(generation)
      end
    ensure
      finish(generation)
    end

    # Settings for the next attempt, picking up any configuration change made
    # since the last one. Nil once the tunnel has been disconnected.
    def next_settings(generation)
      @mutex.synchronize do
        next nil unless current?(generation)

        apply_pending
        [@config, @gateway]
      end
    end

    # One connection, from start to close. Returns the error that ended it, or
    # nil if the tunnel was disconnected. However the connection ends, the
    # local forwarded port must be released here. Otherwise the orphaned
    # listener keeps the port bound, causing connecting apps to hang and
    # reconnects to fail with "address in use".
    def attempt(generation, config, gateway)
      session = connect(generation, config, gateway)
      session&.loop(0.001) { current?(generation) }
      nil
    rescue StandardError => e
      @error = e if current?(generation)
      e
    ensure
      close_session(session, config)
    end

    def retry?(generation, error)
      !error.nil? && RETRY_ERRORS.any? { |type| error.is_a?(type) } && current?(generation)
    end

    # Waits in short steps so that a disconnect takes effect straight away.
    def wait_to_retry(generation)
      deadline = schedule_retry(generation)
      return unless deadline

      sleep([deadline - now, 0.1].min) while current?(generation) && now < deadline
      @mutex.synchronize { @retry_at = nil if @generation == generation }
    end

    # A connection that drops after being made counts as the first failure in
    # a new run, so it is retried quickly. Returns the time of the next
    # attempt, or false if the tunnel has been disconnected.
    def schedule_retry(generation)
      @mutex.synchronize do
        next false unless current?(generation)

        @failures = @connected ? 1 : @failures + 1
        @connected = false
        @retry_at = now + retry_delay(@failures)
      end
    end

    def retry_delay(failures)
      [RETRY_DELAY * (2**(failures - 1)), RETRY_MAX_DELAY].min
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Returns nil if the tunnel was disconnected while waiting for the gateway.
    def connect(generation, config, gateway)
      session = Net::SSH.start(gateway.fetch('host'), gateway.fetch('user', @user), options(gateway))
      return close_session(session, config) unless current?(generation)

      session.forward.local(*forward_args(config))
      mark_connected(generation)
      session
    rescue StandardError
      close_session(session, config)
      raise
    end

    def mark_connected(generation)
      @mutex.synchronize do
        next unless current?(generation)

        @connected = true
        @error = nil
      end
    end

    def finish(generation)
      @mutex.synchronize do
        next unless @generation == generation

        @active = false
        @connected = false
        @retry_at = nil
      end
    end

    # Net::SSH::Connection::Session#close only closes channels and the
    # transport socket; the TCPServer bound by forward.local is only released
    # by forward.cancel_local, so cancel before closing.
    def close_session(session, config)
      return if session.nil?

      release_port(session, config)
      session.close
      nil
    rescue StandardError
      nil
    end

    def release_port(session, config)
      args = [local_port(config)]
      args << local_host(config) if local_host(config)
      session.forward.cancel_local(*args)
    rescue StandardError
      nil
    end

    def forward_args(config)
      args = [local_port(config), remote_host(config), remote_port(config)]
      args.unshift(local_host(config)) if local_host(config)
      args
    end

    def remote_host(config = @config)
      config.fetch('host')
    end

    def remote_port(config = @config)
      config.fetch('remote_port')
    end

    def local_host(config = @config)
      config.fetch('local_ip', nil)
    end

    def local_port(config = @config)
      config.fetch('local_port', remote_port(config))
    end

    # Net::SSH must never prompt on the terminal (for a passphrase or
    # password, say): the curses screen owns it and the prompt would hang the
    # connection thread. Prompts raise instead, recorded as the tunnel's error.
    def options(gateway)
      {
        keepalive: true,
        keepalive_interval: 5,
        port: gateway.fetch('port', 22),
        passphrase: @passphrase,
        non_interactive: true,
        timeout: CONNECT_TIMEOUT
      }
    end
  end
  # rubocop:enable Metrics/ClassLength
end
