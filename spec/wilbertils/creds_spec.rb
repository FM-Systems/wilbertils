require 'spec_helper_lite'
require 'wilbertils'
require 'stringio'
require 'timeout'
require 'tempfile'
require_relative '../support/memory_creds_store'

describe Wilbertils::Creds do
  let(:prefix) { '/example/creds/myapp' }
  let(:values) do
    {
      "#{prefix}/carriers/acme/username" => 'acme-user',
      "#{prefix}/carriers/acme/password" => 'acme-pass',
      "#{prefix}/customers/acme_site1/password" => 'site1-pass',
      "#{prefix}/_reload" => 'marker-1',
      '/example/creds/otherapp/carriers/courier/password' => 'other-app'
    }
  end
  let(:store) { MemoryCredsStore.new(values) }
  let(:log) { StringIO.new }
  let(:clock) { [1000.0] }
  let(:password) { "#{prefix}/carriers/acme/password" }
  let(:down) { Seahorse::Client::NetworkingError.new(StandardError.new('down')) }

  def ref(name)
    "ssm:#{prefix}/#{name}"
  end

  before do
    Wilbertils::Creds.reset!
    Wilbertils::Creds.configure(app: 'myapp', prefix: '/example/creds', store: store, logger: Logger.new(log), reload_check_interval: 600)
    allow(Wilbertils::Creds).to receive(:now) { clock.first }
  end

  after { Wilbertils::Creds.reset! }

  describe '.resolve' do
    it 'replaces refs at any depth, including nested per-site configs' do
      config = {
        transport: 'sftp',
        username: ref('carriers/acme/username'),
        password: ref('carriers/acme/password'),
        'configs' => { 'SITE1' => { 'password' => ref('customers/acme_site1/password'), 'path' => '/in' } },
        also_send_to: [ref('carriers/acme/username'), 'PLAIN']
      }

      expect(described_class.resolve(config)).to eq(
        transport: 'sftp',
        username: 'acme-user',
        password: 'acme-pass',
        'configs' => { 'SITE1' => { 'password' => 'site1-pass', 'path' => '/in' } },
        also_send_to: %w[acme-user PLAIN]
      )
    end

    it 'leaves the original hash alone' do
      config = { password: ref('carriers/acme/password') }
      described_class.resolve(config)
      expect(config[:password]).to eq(ref('carriers/acme/password'))
    end

    it 'passes plain values through without reading Parameter Store' do
      expect(store).not_to receive(:fetch_path)
      expect(described_class.resolve(domain: 'ftp.example.com', port: 21, debug: nil)).to eq(domain: 'ftp.example.com', port: 21, debug: nil)
      expect(described_class).not_to be_loaded
    end

    it 'does not treat embedded text as a ref' do
      config = { a: "x ssm:#{prefix}/carriers/acme/password", b: 'ssm:not-a-path' }
      expect(described_class.resolve(config)).to eq(config)
    end

    it 'raises with the parameter name when a ref is missing' do
      expect { described_class.resolve(password: ref('carriers/nope/password')) }
        .to raise_error(Wilbertils::Creds::Missing, %r{/example/creds/myapp/carriers/nope/password})
    end

    it 'only sees parameters for its own app' do
      expect { described_class.get('/example/creds/otherapp/carriers/courier/password') }.to raise_error(Wilbertils::Creds::Missing)
    end

    it 'hands out copies, so a caller that changes a value changes it for no one else' do
      described_class.get(password) << '-changed'
      described_class.resolve(password: ref('carriers/acme/password'))[:password].replace('other')
      expect(described_class.get(password)).to eq('acme-pass')
    end

    it 'answers every ref in one call from the same read, even if a re-read lands midway' do
      described_class.load!
      store.put("#{prefix}/carriers/acme/username", 'rotated-user')
      store.put(password, 'rotated')
      reread_midway = Class.new(Array) do
        def map
          each_with_index.map do |value, index|
            Wilbertils::Creds.reload! if index == 1 # e.g. a _reload check finishing between two refs
            yield value
          end
        end
      end
      login = reread_midway.new([ref('carriers/acme/username'), ref('carriers/acme/password')])

      expect(described_class.resolve(login)).to eq(%w[acme-user acme-pass])
      expect(described_class.resolve(login)).to eq(%w[rotated-user rotated])
    end
  end

  describe '.load!' do
    it 'reads the app path once and keeps the values' do
      expect(store).to receive(:fetch_path).with(prefix).once.and_call_original
      described_class.load!
      described_class.load!
      expect(described_class.get("#{prefix}/carriers/acme/password")).to eq('acme-pass')
    end

    it 'does not keep the _reload marker as a credential' do
      described_class.load!
      expect(described_class.names).not_to include("#{prefix}/_reload")
      expect(described_class.names).to include("#{prefix}/carriers/acme/password")
    end

    it 'raises when Parameter Store cannot be read, so a process fails at start' do
      allow(store).to receive(:fetch_path).and_raise(Aws::SSM::Errors::AccessDeniedException.new(nil, 'denied'))
      expect { described_class.load! }.to raise_error(Aws::SSM::Errors::AccessDeniedException)
      expect(described_class).not_to be_loaded
    end

    it 'keeps serving what it loaded while Parameter Store is unreachable' do
      described_class.load!
      store.put("#{prefix}/_reload", 'marker-2') # a re-read falls due...
      allow(store).to receive(:fetch_path).and_raise(down) # ...and fails

      described_class.load! # as a forking server's master does before each fork: no read
      clock[0] += 900
      expect(described_class.get(password)).to eq('acme-pass')
      expect(log.string).to include('keeping current values')
    end

    it 'reads under the configured prefix, with or without a trailing slash' do
      described_class.configure(app: 'myapp', prefix: '/example/creds/', store: store)
      expect(described_class.app_path).to eq(prefix)
      expect(described_class.marker_name).to eq("#{prefix}/_reload")
    end

    it 'needs a prefix' do
      expect { described_class.configure(app: 'myapp', store: store) }.to raise_error(ArgumentError, /prefix/)
    end

    it 'checks the marker every 15 minutes unless told otherwise' do
      described_class.configure(app: 'myapp', prefix: '/example/creds', store: store)
      expect(described_class.reload_check_interval).to eq(900)
    end

    it 'requires configure first' do
      described_class.reset!
      expect { described_class.load! }.to raise_error(Wilbertils::Creds::NotConfigured)
    end

    describe 'checking the refs in ref_files' do
      let(:errors) { [] }
      let(:ref_file) do
        Tempfile.new(['carriers', '.yml']).tap do |file|
          file.write("acme:\n  username: \"#{ref('carriers/acme/username')}\"\n  password: \"#{ref('carriers/gone/password')}\"\n")
          file.flush
        end
      end

      def configure_with(files, on_error: ->(e) { errors << e })
        described_class.configure(app: 'myapp', prefix: '/example/creds', store: store, logger: Logger.new(log),
                                  ref_files: files, on_error: on_error)
      end

      after { ref_file.close! }

      it 'reports refs the read did not return, by name, and still loads' do
        configure_with([ref_file.path])
        expect { described_class.load! }.not_to raise_error

        expect(described_class).to be_loaded
        expect(errors.map(&:class)).to eq([Wilbertils::Creds::Missing])
        expect(errors.first.message).to include("#{prefix}/carriers/gone/password")
        expect(errors.first.message).not_to include("#{prefix}/carriers/acme/username")
        expect(log.string).to include("#{prefix}/carriers/gone/password")
        expect(log.string).not_to include('acme-user')
        expect(described_class.get("#{prefix}/carriers/acme/username")).to eq('acme-user')
      end

      it 'stays quiet when every ref is there' do
        store.put("#{prefix}/carriers/gone/password", 'back')
        configure_with([ref_file.path])
        described_class.load!
        expect(errors).to be_empty
      end

      it 'checks once, on the read, not on later calls' do
        configure_with([ref_file.path])
        described_class.load!
        described_class.load!
        expect(errors.size).to eq(1)
      end

      it 'does not let a missing ref file or a failing hook stop the load' do
        configure_with(['/nonexistent/carriers.yml'])
        expect { described_class.load! }.not_to raise_error
        expect(log.string).to include('creds ref check for myapp failed')

        configure_with([ref_file.path], on_error: ->(_) { raise 'hook down' })
        expect { described_class.load! }.not_to raise_error
        expect(described_class).to be_loaded
      end

      it "reports against the load's own read, even if a reload! lands during the scan" do
        configure_with([ref_file.path])
        allow_any_instance_of(Wilbertils::Creds::Verifier).to receive(:names).and_wrap_original do |original|
          store.put("#{prefix}/carriers/gone/password", 'back') # the reload sees the missing one...
          store.delete("#{prefix}/carriers/acme/username")      # ...and loses one the load had
          described_class.reload!
          original.call
        end

        described_class.load!

        expect(errors.size).to eq(1)
        expect(errors.first.message).to include("#{prefix}/carriers/gone/password")
        expect(errors.first.message).not_to include("#{prefix}/carriers/acme/username")
      end

      it 'counts a ref as there when the store answers for it, as a test store standing in for absent names does' do
        allow(store).to receive(:missing) { |name| "stand-in:#{name}" }
        configure_with([ref_file.path])
        described_class.load!
        expect(errors).to be_empty
      end

      it 'checks nothing without ref_files' do
        configure_with([])
        described_class.load!
        expect(errors).to be_empty
      end
    end
  end

  describe 'forced re-read through the _reload marker' do
    before do
      described_class.load! # at 1000, so the first check falls due at 1600
      store.put(password, 'rotated')
    end

    it 'keeps the loaded values while the marker is unchanged' do
      clock[0] += 600
      expect(store).to receive(:fetch_value).with("#{prefix}/_reload").once.and_call_original
      expect(store).not_to receive(:fetch_path)
      expect(described_class.get(password)).to eq('acme-pass')
      expect(log.string).not_to include('reloaded')
    end

    it 'does not check the marker before reload_check_interval has passed' do
      store.put("#{prefix}/_reload", 'marker-2')
      clock[0] += 599
      expect(store).not_to receive(:fetch_value)
      expect(described_class.get(password)).to eq('acme-pass')
    end

    it 're-reads in the caller once the marker has changed, so that caller already gets the new values' do
      store.put("#{prefix}/_reload", 'marker-2')
      clock[0] += 600
      expect(described_class.get(password)).to eq('rotated')
      expect(log.string).to include('_reload changed; reloaded 3 creds for myapp')
    end

    it 'holds other callers until a running check is done, then answers them from it' do
      store.put("#{prefix}/_reload", 'marker-2')
      clock[0] += 600
      read_started = Queue.new
      finish_read = Queue.new
      allow(store).to receive(:fetch_path).and_wrap_original do |original, path|
        read_started << true
        finish_read.pop
        original.call(path)
      end

      Timeout.timeout(5) do
        first = Thread.new { described_class.get(password) }
        read_started.pop # first is re-reading
        second = Thread.new { described_class.get(password) }
        sleep 0.001 until second.status == 'sleep' || !second.alive? # waiting for the check, or answered without it
        finish_read << true
        expect([first.value, second.value]).to eq(%w[rotated rotated])
      end
      expect(store).to have_received(:fetch_path).once
    end

    it 'checks the marker again only after another interval' do
      clock[0] += 600
      described_class.get(password) # checks; the marker hasn't changed
      store.put("#{prefix}/_reload", 'marker-2')

      clock[0] += 599
      expect(described_class.get(password)).to eq('acme-pass')

      clock[0] += 1
      expect(described_class.get(password)).to eq('rotated')
    end

    it 'keeps the current values and reports when the check fails, then retries next interval' do
      errors = []
      described_class.configure(app: 'myapp', prefix: '/example/creds', store: store, logger: Logger.new(log), on_error: ->(e) { errors << e })
      described_class.load! # at 1000, with the default interval: the first check falls due at 1900
      store.put(password, 'rotated-again')
      store.put("#{prefix}/_reload", 'marker-2')
      allow(store).to receive(:fetch_value).and_raise(down)

      clock[0] += 900
      expect(described_class.get(password)).to eq('rotated')
      expect(errors).to eq([down])
      expect(log.string).to include('keeping current values')

      allow(store).to receive(:fetch_value).and_call_original
      clock[0] += 899
      expect(described_class.get(password)).to eq('rotated')
      clock[0] += 1
      expect(described_class.get(password)).to eq('rotated-again')
    end

    it 'calls on_error once the check is over, so a hook can use credentials itself' do
      seen = []
      described_class.configure(app: 'myapp', prefix: '/example/creds', store: store, logger: Logger.new(log),
                                reload_check_interval: 600, on_error: ->(_) { seen << described_class.get(password) })
      described_class.load!
      allow(store).to receive(:fetch_value).and_raise(down)

      clock[0] += 600
      Timeout.timeout(2) { expect(described_class.get(password)).to eq('rotated') }
      expect(seen).to eq(['rotated'])
    end

    it 'answers from memory even if the on_error hook raises' do
      described_class.configure(app: 'myapp', prefix: '/example/creds', store: store, logger: Logger.new(log),
                                reload_check_interval: 600, on_error: ->(_) { raise 'hook broke' })
      described_class.load!
      allow(store).to receive(:fetch_value).and_raise(down)

      clock[0] += 600
      expect(described_class.get(password)).to eq('rotated')
      expect(log.string).to include('creds on_error hook failed: RuntimeError: hook broke')
    end

    it 'reload! re-reads straight away' do
      described_class.reload!
      expect(described_class.get(password)).to eq('rotated')
    end
  end

  describe 'the clients for load! and for _reload checks' do
    let(:patient) { Wilbertils::Creds::SsmStore.new(client: Aws::SSM::Client.new(stub_responses: true, region: 'ap-southeast-2')) }
    let(:quick) { Wilbertils::Creds::SsmStore.new(client: Aws::SSM::Client.new(stub_responses: true, region: 'ap-southeast-2')) }

    before do
      allow(Wilbertils::Creds::SsmStore).to receive(:new).and_call_original
      allow(Wilbertils::Creds::SsmStore).to receive(:new).with(region: 'ap-southeast-2').and_return(patient)
      allow(Wilbertils::Creds::SsmStore).to receive(:new)
        .with(region: 'ap-southeast-2', client_options: Wilbertils::Creds::SsmStore::CHECK_CLIENT).and_return(quick)
      described_class.configure(app: 'myapp', prefix: '/example/creds', region: 'ap-southeast-2', reload_check_interval: 600)
      [patient, quick].each do |ssm|
        ssm.client.stub_responses(:get_parameter, parameter: { name: "#{prefix}/_reload", value: 'marker-1' })
        ssm.client.stub_responses(:get_parameters_by_path, parameters: [{ name: password, value: 'acme-pass' }])
      end
    end

    def operations(ssm)
      ssm.client.api_requests.map { |request| request[:operation_name] }
    end

    it 'loads through the patient client and checks _reload through the one that gives up sooner' do
      described_class.load!
      clock[0] += 600
      expect(described_class.get(password)).to eq('acme-pass')
      expect(operations(patient)).to eq(%i[get_parameter get_parameters_by_path])
      expect(operations(quick)).to eq(%i[get_parameter])
    end

    it 'gives both a fresh client in a forked child' do
      expect(patient).to receive(:reset_client!)
      expect(quick).to receive(:reset_client!)
      described_class.after_fork!
    end
  end

  describe 'a re-read that does not return every loaded name' do
    let(:username) { "#{prefix}/carriers/acme/username" }
    let(:site_password) { "#{prefix}/customers/acme_site1/password" }
    let(:errors) { [] }

    before do
      described_class.configure(app: 'myapp', prefix: '/example/creds', store: store, logger: Logger.new(log),
                                reload_check_interval: 600, on_error: ->(e) { errors << e })
      described_class.load!
    end

    def bump_and_check(marker)
      store.put("#{prefix}/_reload", marker)
      clock[0] += 600
      described_class.get(username)
    end

    it 'keeps the loaded value of a name it no longer returns, applies the rest and reports it' do
      store.delete(password)
      store.put(username, 'rotated-user')
      bump_and_check('marker-2')

      expect(described_class.get(password)).to eq('acme-pass')
      expect(described_class.get(username)).to eq('rotated-user')
      expect(log.string).to include('reloaded 2 creds for myapp')
      expect(errors.size).to eq(1)
      expect(errors.first).to be_a(Wilbertils::Creds::Missing)
      expect(errors.first.message).to include('did not return 1 of the loaded creds for myapp', password)

      store.put(password, 'rotated') # back, and changed
      bump_and_check('marker-3')
      expect(described_class.get(password)).to eq('rotated')
      expect(errors.size).to eq(1)
    end

    it 'keeps every value when the re-read comes back empty' do
      [password, username, site_password].each { |name| store.delete(name) }
      bump_and_check('marker-2')

      expect(described_class.names).to contain_exactly(password, username, site_password)
      expect(described_class.get(password)).to eq('acme-pass')
      expect(errors.first.message).to include('did not return 3 of the loaded creds')
    end

    it 'reload! takes the store as it is, so creds:verify reports what is missing' do
      store.delete(password)
      described_class.reload!
      expect(described_class.names).not_to include(password)
    end
  end

  describe '.after_fork!' do
    it 'keeps the snapshot and gives the store a fresh client' do
      ssm = Wilbertils::Creds::SsmStore.new(client: Aws::SSM::Client.new(stub_responses: true, region: 'ap-southeast-2'))
      described_class.configure(app: 'myapp', prefix: '/example/creds', store: ssm)
      ssm.client.stub_responses(:get_parameter, Aws::SSM::Errors::ParameterNotFound.new(nil, 'none'))
      ssm.client.stub_responses(:get_parameters_by_path, parameters: [{ name: password, value: 'acme-pass' }])
      described_class.load!

      expect(ssm).to receive(:reset_client!)
      described_class.after_fork!
      expect(described_class.get(password)).to eq('acme-pass')
    end

    it 'checks before its first answer in a child forked long after the parent loaded' do
      described_class.load!
      clock[0] += 3600 # e.g. a worker respawned long after the parent loaded
      described_class.after_fork!
      store.put(password, 'rotated')
      store.put("#{prefix}/_reload", 'marker-2')

      expect(described_class.get(password)).to eq('rotated')
    end
  end

  describe 'never exposing values' do
    it 'keeps values out of status, inspect and the log' do
      described_class.load!
      snapshot = described_class.instance_variable_get(:@snapshot)
      text = [described_class.status, snapshot.inspect, snapshot.to_s, store.inspect, log.string].join("\n")
      expect(text).not_to include('acme-pass')
      expect(text).not_to include('site1-pass')
      expect(described_class.status).to include('count=3')
    end
  end

  describe Wilbertils::Creds::SsmStore do
    let(:client) { Aws::SSM::Client.new(stub_responses: true, region: 'ap-southeast-2') }
    subject(:ssm) { described_class.new(client: client) }

    it 'reads every page of a path, decrypted' do
      client.stub_responses(:get_parameters_by_path, [
        { parameters: [{ name: '/p/a', value: '1' }], next_token: 'page-2' },
        { parameters: [{ name: '/p/b', value: '2' }], next_token: nil }
      ])

      expect(ssm.fetch_path('/p')).to eq('/p/a' => '1', '/p/b' => '2')
      requests = client.api_requests.map { |r| r[:params] }
      expect(requests).to eq([
        { path: '/p', recursive: true, with_decryption: true, max_results: 10 },
        { path: '/p', recursive: true, with_decryption: true, max_results: 10, next_token: 'page-2' }
      ])
    end

    it 'returns nil for a missing marker' do
      client.stub_responses(:get_parameter, 'ParameterNotFound')
      expect(ssm.fetch_value('/p/_reload')).to be_nil
    end

    it 'builds its own client with adaptive retries and short timeouts' do
      store = described_class.new(region: 'ap-southeast-2', client_options: { stub_responses: true })
      expect(store.client.config.retry_mode).to eq('adaptive')
      expect(store.client.config.max_attempts).to eq(3)
      expect(store.client.config.http_open_timeout).to eq(2)
      expect(store.client.config.http_read_timeout).to eq(5)
    end

    it 'gives _reload checks a client that gives up within about 3 seconds' do
      store = described_class.new(region: 'ap-southeast-2', client_options: described_class::CHECK_CLIENT.merge(stub_responses: true))
      expect(store.client.config.retry_mode).to eq('adaptive')
      expect(store.client.config.max_attempts).to eq(2)
      expect(store.client.config.http_open_timeout).to eq(0.5)
      expect(store.client.config.http_read_timeout).to eq(0.5)
    end

    it 'lets client_options override the defaults' do
      store = described_class.new(region: 'ap-southeast-2', client_options: { stub_responses: true, http_read_timeout: 30 })
      expect(store.client.config.http_read_timeout).to eq(30)
    end

    it 'builds a new client in a forked process' do
      store = described_class.new(region: 'ap-southeast-2', client_options: { stub_responses: true })
      parent_client = store.client
      allow(Process).to receive(:pid).and_return(Process.pid + 1)
      expect(store.client).not_to equal(parent_client)
    end
  end

  describe Wilbertils::Creds::Verifier do
    it 'lists OK, MISSING and WRONG APP refs by name only' do
      file = Tempfile.new(['refs', '.yml'])
      file.write(<<~YAML)
        ACME:
          password: "ssm:#{prefix}/carriers/acme/password"
          username: "ssm:#{prefix}/carriers/gone/username"
        OTHER:
          password: "ssm:/example/creds/otherapp/carriers/courier/password"
      YAML
      file.close
      out = StringIO.new

      expect(described_class.new([file.path]).run(out)).to be(false)
      expect(out.string).to include("OK        #{prefix}/carriers/acme/password")
      expect(out.string).to include("MISSING   #{prefix}/carriers/gone/username")
      expect(out.string).to include('WRONG APP /example/creds/otherapp/carriers/courier/password')
      expect(out.string).not_to include('acme-pass')
    end
  end
end
