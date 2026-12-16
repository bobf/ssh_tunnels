# frozen_string_literal: true

module SshTunnels
  # Decides at launch whether the SSH key passphrase is needed, so the prompt
  # can be skipped when it would never be used.
  #
  # The passphrase is needed if any key file that Net::SSH would offer to a
  # gateway is encrypted and not already held by the SSH agent. Net::SSH uses
  # agent keys through the agent and skips the matching key files, so their
  # passphrase is never asked for. The key files are those set by
  # `IdentityFile` in the SSH configuration for each gateway, or Net::SSH's
  # default list when none is set.
  #
  # Anything that cannot be checked (a key file in an unknown format, say)
  # counts as needing the passphrase, so the worst case is the prompt as
  # before.
  class PassphraseCheck
    # Net::SSH::Authentication::Session#default_keys
    DEFAULT_KEYS = %w[
      ~/.ssh/id_ed25519 ~/.ssh/id_rsa ~/.ssh/id_dsa ~/.ssh/id_ecdsa
      ~/.ssh2/id_ed25519 ~/.ssh2/id_rsa ~/.ssh2/id_dsa ~/.ssh2/id_ecdsa
    ].freeze
    OPENSSH_HEADER = '-----BEGIN OPENSSH PRIVATE KEY-----'
    OPENSSH_MAGIC = "openssh-key-v1\0"

    # True if the passphrase should be asked for. A failure while checking
    # (an unreadable SSH configuration, say) asks, as before.
    def self.needed_for?(hosts)
      new(key_files(hosts), agent_blobs).needed?
    rescue StandardError
      true
    end

    def self.key_files(hosts)
      hosts.flat_map { |host| Array(Net::SSH.configuration_for(host, true).fetch(:keys, DEFAULT_KEYS)) }
           .map { |path| File.expand_path(path) }
           .uniq
           .select { |path| File.file?(path) }
    end

    # Public keys held by the SSH agent, as blobs. Empty if no agent is running.
    def self.agent_blobs
      agent = Net::SSH::Authentication::Agent.connect
      agent.identities.map(&:to_blob)
    rescue Net::SSH::Authentication::AgentError, SystemCallError
      []
    ensure
      agent&.close
    end

    def initialize(key_files, agent_blobs)
      @key_files = key_files
      @agent_blobs = agent_blobs
    end

    def needed?
      @key_files.any? { |path| encrypted?(path) && !in_agent?(path) }
    end

    private

    # Reads the key's header rather than trying to decrypt it, which is slow
    # for OpenSSH keys and cannot tell a wrong passphrase from a damaged file.
    def encrypted?(path)
      data = File.read(path)
      return openssh_encrypted?(data) if data.include?(OPENSSH_HEADER)

      data.include?('ENCRYPTED')
    rescue SystemCallError
      false # unreadable: a passphrase would not help
    end

    # An OpenSSH key starts with a magic string followed by the cipher name,
    # which is "none" for a key without a passphrase.
    def openssh_encrypted?(data)
      raw = data.lines.grep_v(/-----/).join.unpack1('m')
      return true unless raw.start_with?(OPENSSH_MAGIC)

      Net::SSH::Buffer.new(raw.byteslice(OPENSSH_MAGIC.bytesize..)).read_string != 'none'
    rescue StandardError
      true
    end

    def in_agent?(path)
      public_key = "#{path}.pub"
      return false unless File.file?(public_key)

      @agent_blobs.include?(Net::SSH::KeyFactory.load_public_key(public_key).to_blob)
    rescue StandardError
      false
    end
  end
end
