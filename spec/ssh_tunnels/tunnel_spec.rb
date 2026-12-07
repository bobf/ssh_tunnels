# frozen_string_literal: true

require 'timeout'

# Fake net-ssh forwarder backed by a shared `bound_ports` array that stands in
# for the OS port table: binding an already-bound port raises EADDRINUSE, just
# as the real local forward does. This lets us reproduce the original bug where
# a dropped tunnel left its local port bound and blocked reconnection.
class FakeForward
  def initialize(session)
    @session = session
    @registered = []
  end

  def local(local_port, *_rest)
    raise Errno::EADDRINUSE, local_port.to_s if @session.bound_ports.include?(local_port)

    @session.bound_ports << local_port
    @registered << local_port
    @session.bound_port = local_port
  end

  # Only releases ports this forwarder bound itself, mirroring the real
  # cancel_local, which only closes sockets in @local_forwarded_ports.
  def cancel_local(local_port, _bind_address = '127.0.0.1')
    return unless @registered.delete(local_port)

    @session.bound_ports.delete(local_port)
  end
end

# Fake net-ssh session. `loop_behavior: :raise` simulates the connection
# dropping mid-loop; `:clean` runs until the tunnel sets @active to false.
# Like the real Net::SSH session, `close` does NOT release forwarded ports —
# only `forward.cancel_local` does.
class FakeSession
  attr_accessor :bound_port
  attr_reader :bound_ports, :closed

  def initialize(loop_behavior:, bound_ports:)
    @loop_behavior = loop_behavior
    @bound_ports = bound_ports
    @closed = false
  end

  def forward
    @forward ||= FakeForward.new(self)
  end

  def loop(_interval)
    raise Net::SSH::Disconnect, 'connection lost' if @loop_behavior == :raise

    sleep(0.001) while yield
  end

  def close
    @closed = true
  end
end

RSpec.describe SshTunnels::Tunnel do
  subject(:tunnel) { described_class.new('postgres', 'bob', config, gateway, 'secret') }

  let(:config) { { 'host' => 'db.internal', 'remote_port' => 5432, 'local_port' => 6000 } }
  let(:gateway) { { 'host' => 'gateway.example.com', 'user' => 'deploy' } }
  let(:bound_ports) { [] }

  let(:failing_session) { FakeSession.new(loop_behavior: :raise, bound_ports: bound_ports) }
  let(:healthy_session) { FakeSession.new(loop_behavior: :clean, bound_ports: bound_ports) }

  def wait_for
    Timeout.timeout(2) { sleep(0.001) until yield }
  end

  def join_thread
    tunnel.instance_variable_get(:@thread).join
  end

  before { stub_const('SshTunnels::Tunnel::RETRY_DELAY', 0.01) }

  describe 'connection drop' do
    before { allow(Net::SSH).to receive(:start).and_return(failing_session) }

    after { tunnel.shutdown }

    it 'releases the local port so the session no longer holds it' do
      tunnel.open
      wait_for { failing_session.closed }

      expect(failing_session.closed).to be(true)
      wait_for { bound_ports.empty? }
    end

    it 'records the error and stays active while retrying' do
      stub_const('SshTunnels::Tunnel::RETRY_DELAY', 60)
      tunnel.open
      wait_for { tunnel.retrying? }

      expect(tunnel.error).to be_a(Net::SSH::Disconnect)
      expect(tunnel.active?).to be(true)
      expect(tunnel.retry_in).to be_between(1, 60)
      expect(bound_ports).to be_empty
    end
  end

  describe 'reconnecting after a drop' do
    before { allow(Net::SSH).to receive(:start).and_return(failing_session, healthy_session) }

    it 'reconnects on its own without a port conflict and clears the previous error' do
      tunnel.open
      wait_for { healthy_session.bound_port }

      expect(tunnel.active?).to be(true)
      expect(tunnel.connecting?).to be(false)
      expect(tunnel.retrying?).to be(false)
      expect(tunnel.error).to be_nil
      expect(bound_ports).to eq([6000])

      tunnel.shutdown
    end
  end

  describe 'retrying' do
    after { tunnel.shutdown }

    it 'waits longer after each failure in a row, up to a limit' do
      stub_const('SshTunnels::Tunnel::RETRY_DELAY', 2)
      delays = (1..7).map { |failures| tunnel.send(:retry_delay, failures) }

      expect(delays).to eq([2, 4, 8, 16, 32, 60, 60])
    end

    it 'counts failures in a row' do
      allow(Net::SSH).to receive(:start).and_raise(Errno::ECONNREFUSED)
      tunnel.open
      wait_for { tunnel.failures >= 3 }

      expect(tunnel.error).to be_a(Errno::ECONNREFUSED)
      expect(tunnel.active?).to be(true)
    end

    it 'stops waiting as soon as the tunnel is disconnected' do
      stub_const('SshTunnels::Tunnel::RETRY_DELAY', 60)
      allow(Net::SSH).to receive(:start).and_raise(Errno::ECONNREFUSED)
      tunnel.open
      wait_for { tunnel.retrying? }

      Timeout.timeout(1) { tunnel.shutdown }

      expect(tunnel.active?).to be(false)
      expect(tunnel.retrying?).to be(false)
      expect(Net::SSH).to have_received(:start).once
    end

    it 'stops retrying a tunnel removed from the configuration' do
      stub_const('SshTunnels::Tunnel::RETRY_DELAY', 60)
      allow(Net::SSH).to receive(:start).and_raise(Errno::ECONNREFUSED)
      tunnel.open
      wait_for { tunnel.retrying? }

      tunnel.remove

      expect(tunnel.active?).to be(false)
    end

    it 'uses settings changed while waiting on the next attempt' do
      allow(Net::SSH).to receive(:start).and_return(failing_session, healthy_session)
      stub_const('SshTunnels::Tunnel::RETRY_DELAY', 0.3)
      tunnel.open
      wait_for { tunnel.retrying? }

      tunnel.update(config.merge('local_port' => 7000), gateway)
      wait_for { healthy_session.bound_port }

      expect(healthy_session.bound_port).to eq(7000)
      expect(tunnel.changed?).to be(false)
    end

    [
      Net::SSH::AuthenticationFailed.new('rejected'),
      Net::SSH::HostKeyMismatch.new('changed'),
      KeyError.new('bad setting')
    ].each do |error|
      it "gives up after #{error.class}" do
        allow(Net::SSH).to receive(:start).and_raise(error)
        tunnel.open
        join_thread

        expect(tunnel.error).to equal(error)
        expect(tunnel.active?).to be(false)
        expect(Net::SSH).to have_received(:start).once
      end
    end
  end

  describe 'failure while establishing the tunnel' do
    before do
      stub_const('SshTunnels::Tunnel::RETRY_DELAY', 60)
      bound_ports << 6000 # local port already taken by something else
      allow(Net::SSH).to receive(:start).and_return(failing_session)
    end

    it 'closes the session and records the error without raising' do
      expect { tunnel.open }.not_to raise_error
      wait_for { tunnel.retrying? }

      expect(failing_session.closed).to be(true)
      expect(tunnel.error).to be_a(Errno::EADDRINUSE)
      expect(bound_ports).to eq([6000]) # the pre-existing binding is left untouched

      tunnel.shutdown
    end
  end

  describe 'connecting in the background' do
    let(:gate) { Queue.new }

    before do
      allow(Net::SSH).to receive(:start) do
        gate.pop
        healthy_session
      end
    end

    it 'returns from open before the gateway answers and reports itself connecting' do
      tunnel.open

      expect(tunnel.active?).to be(true)
      expect(tunnel.connecting?).to be(true)

      gate << :go
      wait_for { !tunnel.connecting? }
      expect(tunnel.active?).to be(true)
      expect(bound_ports).to eq([6000])

      tunnel.shutdown
    end

    it 'disconnects without waiting and closes the session once the gateway answers' do
      tunnel.open
      wait_for { gate.num_waiting == 1 }
      tunnel.disconnect

      expect(tunnel.active?).to be(false)

      thread = tunnel.instance_variable_get(:@thread)
      gate << :go
      thread.join

      expect(healthy_session.closed).to be(true)
      expect(bound_ports).to be_empty
      expect(tunnel.error).to be_nil
    end

    it 'leaves a newer connection alone when a cancelled attempt finishes' do
      stale = FakeSession.new(loop_behavior: :raise, bound_ports: bound_ports)
      allow(Net::SSH).to receive(:start).and_invoke(->(*) { gate.pop && stale }, ->(*) { healthy_session })

      tunnel.open
      wait_for { gate.num_waiting == 1 }
      stale_thread = tunnel.instance_variable_get(:@thread)
      tunnel.disconnect
      tunnel.open
      wait_for { !tunnel.connecting? }

      gate << :go
      stale_thread.join

      expect(tunnel.active?).to be(true)
      expect(tunnel.error).to be_nil
      expect(bound_ports).to eq([6000])

      tunnel.shutdown
    end
  end

  describe 'connection options' do
    before { allow(Net::SSH).to receive(:start).and_return(healthy_session) }

    it 'never prompts on the terminal and limits how long a connection attempt takes' do
      tunnel.open
      wait_for { !tunnel.connecting? }
      tunnel.shutdown

      expect(Net::SSH).to have_received(:start).with(
        'gateway.example.com', 'deploy',
        hash_including(non_interactive: true, timeout: described_class::CONNECT_TIMEOUT)
      )
    end
  end
end

RSpec.describe SshTunnels::Tunnel, 'configuration reload' do
  subject(:tunnel) { described_class.new('postgres', 'bob', config, gateway, 'secret') }

  let(:config) { { 'host' => 'db.internal', 'remote_port' => 5432, 'local_port' => 6000 } }
  let(:gateway) { { 'host' => 'gateway.example.com', 'user' => 'deploy' } }
  let(:new_config) { config.merge('local_port' => 7000) }
  let(:bound_ports) { [] }
  let(:session) { FakeSession.new(loop_behavior: :clean, bound_ports: bound_ports) }

  before { allow(Net::SSH).to receive(:start).and_return(session) }

  def wait_for
    Timeout.timeout(2) { sleep(0.001) until yield }
  end

  def build(name, config: self.config, gateway: self.gateway)
    described_class.new(name, 'bob', config, gateway, 'secret')
  end

  describe '#update' do
    it 'applies new settings immediately while disconnected' do
      tunnel.update(new_config, gateway)

      expect(tunnel.config).to eq(new_config)
      expect(tunnel.changed?).to be(false)
    end

    it 'defers new settings while connected and applies them on disconnect' do
      tunnel.open
      tunnel.update(new_config, gateway)

      expect(tunnel.config).to eq(config)
      expect(tunnel.changed?).to be(true)

      tunnel.shutdown

      expect(tunnel.config).to eq(new_config)
      expect(tunnel.changed?).to be(false)
    end

    it 'applies deferred settings when reconnecting after the connection dropped' do
      tunnel.open
      tunnel.update(new_config, gateway)
      tunnel.instance_variable_set(:@active, false) # simulate the run loop ending on its own
      tunnel.instance_variable_get(:@thread).join

      tunnel.open
      expect(tunnel.config).to eq(new_config)
      tunnel.shutdown
    end

    it 'drops a pending change if the settings are reverted before disconnecting' do
      tunnel.open
      tunnel.update(new_config, gateway)
      tunnel.update(config, gateway)

      expect(tunnel.changed?).to be(false)
      tunnel.shutdown
      expect(tunnel.config).to eq(config)
    end

    it 'clears the removed flag' do
      tunnel.remove
      tunnel.update(config, gateway)

      expect(tunnel.removed?).to be(false)
    end
  end

  describe '.reconcile' do
    it 'keeps the existing object for a tunnel that is still configured' do
      current = [tunnel]
      result = described_class.reconcile(current, [build('postgres', config: new_config)])

      expect(result).to eq([tunnel])
      expect(tunnel.config).to eq(new_config)
    end

    it 'adds new tunnels and drops inactive removed ones, in configuration order' do
      redis = build('redis')
      result = described_class.reconcile([tunnel], [redis, build('postgres')])

      expect(result.map(&:name)).to eq(%w[redis postgres])
      expect(result.last).to equal(tunnel)
    end

    it 'keeps a removed tunnel that is still connected and flags it' do
      tunnel.open
      wait_for { !tunnel.connecting? }
      result = described_class.reconcile([tunnel], [build('redis')])

      expect(result.map(&:name)).to eq(%w[redis postgres])
      expect(tunnel.removed?).to be(true)
      expect(tunnel.active?).to be(true)
      tunnel.shutdown
    end

    it 'stops a removed tunnel that is still connecting' do
      allow(Net::SSH).to receive(:start) { sleep(0.05) && session }
      tunnel.open
      described_class.reconcile([tunnel], [])

      expect(tunnel.removed?).to be(true)
      expect(tunnel.active?).to be(false)
      tunnel.shutdown
    end

    it 'un-flags a removed tunnel that reappears in the configuration' do
      tunnel.open
      wait_for { !tunnel.connecting? }
      described_class.reconcile([tunnel], [])
      result = described_class.reconcile([tunnel], [build('postgres')])

      expect(result).to eq([tunnel])
      expect(tunnel.removed?).to be(false)
      tunnel.shutdown
    end
  end
end
