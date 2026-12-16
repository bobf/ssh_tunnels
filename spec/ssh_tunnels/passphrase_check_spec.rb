# frozen_string_literal: true

require 'tmpdir'

RSpec.describe SshTunnels::PassphraseCheck do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  def generate_key(name, type: 'ed25519', passphrase: '', format: nil)
    path = File.join(@dir, name)
    args = ['ssh-keygen', '-q', '-t', type, '-N', passphrase, '-C', '', '-f', path]
    args += ['-m', format] if format
    system(*args, exception: true)
    path
  end

  def blob(path)
    Net::SSH::KeyFactory.load_public_key("#{path}.pub").to_blob
  end

  def check(files, agent_blobs = [])
    described_class.new(files, agent_blobs)
  end

  before { skip 'ssh-keygen is not installed' unless system('which ssh-keygen', out: File::NULL) }

  it 'is not needed when there are no key files' do
    expect(check([]).needed?).to be(false)
  end

  it 'is not needed for keys without a passphrase' do
    keys = [generate_key('plain'), generate_key('plain_pem', type: 'rsa', format: 'PEM')]

    expect(check(keys).needed?).to be(false)
  end

  it 'is needed for an encrypted OpenSSH key' do
    expect(check([generate_key('locked', passphrase: 'secret')]).needed?).to be(true)
  end

  it 'is needed for an encrypted PEM key' do
    key = generate_key('locked_pem', type: 'rsa', passphrase: 'secret', format: 'PEM')

    expect(check([key]).needed?).to be(true)
  end

  it 'is not needed when the agent holds every encrypted key' do
    key = generate_key('locked', passphrase: 'secret')

    expect(check([key], [blob(key)]).needed?).to be(false)
  end

  it 'is needed when the agent holds a different key' do
    key = generate_key('locked', passphrase: 'secret')
    other = generate_key('other')

    expect(check([key], [blob(other)]).needed?).to be(true)
  end

  it 'is needed when an encrypted key has no public key file to compare with the agent' do
    key = generate_key('locked', passphrase: 'secret')
    agent_blobs = [blob(key)]
    File.delete("#{key}.pub")

    expect(check([key], agent_blobs).needed?).to be(true)
  end

  it 'is needed for a key file it cannot make sense of' do
    path = File.join(@dir, 'damaged')
    File.write(path, "-----BEGIN OPENSSH PRIVATE KEY-----\nbm90IGEga2V5\n-----END OPENSSH PRIVATE KEY-----\n")

    expect(check([path]).needed?).to be(true)
  end

  describe '.key_files' do
    it 'uses the IdentityFile set for the host, skipping files that do not exist' do
      key = generate_key('gateway_key')
      allow(Net::SSH).to receive(:configuration_for).with('gw', true)
                                                    .and_return(keys: [key, File.join(@dir, 'missing')])

      expect(described_class.key_files(['gw'])).to eq([key])
    end

    it 'falls back to the Net::SSH default keys' do
      allow(Net::SSH).to receive(:configuration_for).and_return({})
      allow(File).to receive(:file?).and_return(true)

      expect(described_class.key_files(['gw'])).to eq(described_class::DEFAULT_KEYS.map { |key| File.expand_path(key) })
    end
  end

  describe '.needed_for?' do
    it 'asks for the passphrase if the check fails' do
      allow(Net::SSH).to receive(:configuration_for).and_raise(ArgumentError)

      expect(described_class.needed_for?(['gw'])).to be(true)
    end
  end
end
