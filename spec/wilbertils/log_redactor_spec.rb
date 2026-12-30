require 'spec_helper_lite'
require 'wilbertils'
require 'net/http'
require 'socket'
require 'stringio'

describe Wilbertils::LogRedactor do
  let(:secret) { 'aB$1&c<d"e/f+g' }

  def redact(content, secrets = secret)
    described_class.redact(content) { secrets }
  end

  describe 'fields' do
    it 'masks credentials and keeps everything else' do
      content = {
        body: 'weight=5',
        options: { path: 'quote', username: 'me', password: 'pw', headers: { 'Authorization' => 'Basic abc', 'Account-Number' => '123' } },
        items: [{ quantity: 1, token: 't' }]
      }
      expect(described_class.redact(content)).to eq(
        body: 'weight=5',
        options: { path: 'quote', username: 'me', password: '[FILTERED]', headers: { 'Authorization' => '[FILTERED]', 'Account-Number' => '123' } },
        items: [{ quantity: 1, token: '[FILTERED]' }]
      )
    end

    it 'masks ids that can be API keys' do
      expect(described_class.redact(client_id: 'id', client_secret: 's', user_id: 'u', account_number: '1')).to eq(
        client_id: '[FILTERED]', client_secret: '[FILTERED]', user_id: '[FILTERED]', account_number: '1'
      )
    end

    it 'keeps the names of nested credentials' do
      expect(described_class.redact('Carton|1' => { api_credentials: { login: 'id' }, body: 'a=1' })).to eq('Carton|1' => { api_credentials: { login: '[FILTERED]' }, body: 'a=1' })
    end

    it 'masks hyphenated header names' do
      %w[X-API-Key Api-Key Shared-Key Client-Id X-Acme-Token Auth Set-Cookie].each { |header| expect(described_class.redact(header => 'k')).to eq(header => '[FILTERED]') }
    end

    it 'shows when a credential, or part of it, is missing' do
      expect(described_class.redact(password: nil, token: '', secret: 'user,', api_credentials: { client_id: 'id', client_secret: nil })).to eq(
        password: nil, token: '', secret: '[FILTERED],', api_credentials: { client_id: '[FILTERED]', client_secret: nil }
      )
    end

    it 'masks the fields the app picks out, by name and value' do
      pin = ->(name, value) { name == 'pin' && value != 'none' }
      expect(described_class.redact({ pin: '1234', other: { 'pin' => 'none' }, url: 'https://acme.example/?pin=1234' }, pin)).to eq(
        pin: '[FILTERED]', other: { 'pin' => 'none' }, url: 'https://acme.example/?pin=[FILTERED]'
      )
    end
  end

  describe 'a URL or form' do
    it 'masks credentials in the query string' do
      expect(described_class.redact('Sending to https://acme.example/jobs?format=xml&token=abc for job 1')).to eq('Sending to https://acme.example/jobs?format=xml&token=[FILTERED] for job 1')
    end

    it 'leaves other parameters alone' do
      expect(described_class.redact('https://acme.example/jobs?labels=true')).to eq('https://acme.example/jobs?labels=true')
    end

    it 'masks nested and encoded names' do
      expect(described_class.redact('user[password]=abc&user[name]=me&account%5Buser_id%5D=abc')).to eq('user[password]=[FILTERED]&user[name]=me&account%5Buser_id%5D=[FILTERED]')
      expect(described_class.redact('user[pin]=1234', ->(name, _) { name == 'pin' })).to eq('user[pin]=[FILTERED]')
    end

    it 'masks all of a value in a form, even if it is not encoded' do
      expect(described_class.redact('weight=1&password=a\\b"c d&token=&note=x y')).to eq('weight=1&password=[FILTERED]&token=&note=x y')
      expect(described_class.redact('password=  &weight=1')).to eq('password=  &weight=1')
    end

    it 'masks credentials in a URL that is itself a parameter' do
      expect(described_class.redact('job=1&url=https://acme.example/?token=abc&state=2')).to eq('job=1&url=https://acme.example/?token=[FILTERED]&state=2')
      expect(described_class.redact('Sending to https://acme.example/?next=https://acme.example/?token=abc for job 1')).to eq('Sending to https://acme.example/?next=https://acme.example/?token=[FILTERED] for job 1')
    end

    it 'masks credentials in a URL or form that is encoded itself' do
      expect(described_class.redact('job=1&url=https%3A%2F%2Facme.example%2F%3Ftoken%3Dabc%26state%3D2&note=x')).to eq('job=1&url=https%3A%2F%2Facme.example%2F%3Ftoken%3D[FILTERED]%26state%3D2&note=x')
      expect(described_class.redact(url: 'https%3A%2F%2Facme.example%2F%3Fuser%5Bpassword%5D%3Da+b%22c')).to eq(url: 'https%3A%2F%2Facme.example%2F%3Fuser%5Bpassword%5D%3D[FILTERED]')
      twice = CGI.escape("https://acme.example/?next=#{CGI.escape('https://acme.example/?token=abc&state=2')}&job=1")
      expect(described_class.redact("url=#{twice}")).to eq("url=#{twice.sub('abc', '[FILTERED]')}")
      expect(described_class.redact('url=%253Ftoken%253Dabc&note=x')).to eq('url=%253Ftoken%253D[FILTERED]&note=x')
    end

    it 'leaves other encoded parameters exactly as they were' do
      expect(described_class.redact('url=https%3a%2f%2Facme.example/%3Flabels%3Dtrue%20x&data=YWJj%3D%3D')).to eq('url=https%3a%2f%2Facme.example/%3Flabels%3Dtrue%20x&data=YWJj%3D%3D')
    end

    it 'masks what is nested too deep to look at' do
      expect(described_class.redact("https://acme.example/#{'?next=' * 20_000}abc")).to eq("https://acme.example/#{'?next=' * 6}[FILTERED]")
      expect(described_class.redact("url=#{6.times.inject('?token=abc') { |url, _| CGI.escape(url) }}")).to eq('url=[FILTERED]')
    end

    it 'keeps what comes after a URL' do
      expect(described_class.redact('{"url":"https://acme.example/?token=abc","state":2}')).to eq('{"url":"https://acme.example/?token=[FILTERED]","state":2}')
      expect(described_class.redact('job=1 url=https://acme.example/?token=abc failed')).to eq('job=1 url=https://acme.example/?token=[FILTERED] failed')
      expect(described_class.redact('<url>https://acme.example/?token=abc</url><state>2</state>')).to eq('<url>https://acme.example/?token=[FILTERED]</url><state>2</state>')
      expect(described_class.redact('<url>https://acme.example/?token=</url><state>2</state>')).to eq('<url>https://acme.example/?token=</url><state>2</state>')
    end

    it 'masks all of a value that has < or > in it' do
      expect(described_class.redact('Sending to https://acme.example/?token=a<b>c for job 1')).to eq('Sending to https://acme.example/?token=[FILTERED] for job 1')
    end

    it 'masks a form in an XML element' do
      expect(described_class.redact('<query>token=abc&amp;job=1</query>')).to eq('<query>token=[FILTERED]&amp;job=1</query>')
    end
  end

  describe 'a known secret in a serialized body' do
    it 'is masked in JSON' do
      expect(redact(body: { Key: secret, State: 2 }.to_json)).to eq(body: '{"Key":"[FILTERED]","State":2}')
      expect(redact(JSON.generate(Key: secret))).to eq('{"Key":"[FILTERED]"}')
      expect(redact(JSON.generate({ Key: "caf\u00e9-key" }, ascii_only: true), "caf\u00e9-key")).to eq('{"Key":"[FILTERED]"}')
      expect(redact('{"Key":"caf\u00E9-key"}', "caf\u00e9-key")).to eq('{"Key":"[FILTERED]"}')
    end

    it 'is masked in XML' do
      expect(redact('<code>aB$1&amp;c&lt;d"e/f+g</code><branch>SYD</branch>')).to eq('<code>[FILTERED]</code><branch>SYD</branch>')
      expect(redact('<code>ab&apos;cd</code><code>ab&#39;cd</code>', "ab'cd")).to eq('<code>[FILTERED]</code><code>[FILTERED]</code>')
    end

    it 'is masked in a query string, encoded or not' do
      expect(redact("Name=me&Password=#{secret}&Request=x")).to eq('Name=me&Password=[FILTERED]&Request=x')
      expect(redact(URI.encode_www_form(Code: secret, a: 1))).to eq('Code=[FILTERED]&a=1')
      expect(redact(URI.encode_www_form(Code: 'ab~cd/ef'), 'ab~cd/ef')).to eq('Code=[FILTERED]')
      expect(redact('Code=ab~cd%2fef%3Agh&a=1', 'ab~cd/ef:gh')).to eq('Code=[FILTERED]&a=1')
      expect(redact(URI.encode_www_form(url: "https://acme.example/?#{URI.encode_www_form(code: secret)}"))).to eq('url=https%3A%2F%2Facme.example%2F%3Fcode%3D[FILTERED]')
    end

    it 'is masked in hash keys, symbols and other objects' do
      expect(redact({ 'key-abcdef' => 1, type: :abcdef, other: Struct.new(:a).new('abcdef'), quantity: 2 }, 'abcdef')).to eq(
        'key-[FILTERED]' => 1, type: ':[FILTERED]', other: '#<struct a="[FILTERED]">', quantity: 2
      )
      expect(redact({ credentials: { 'abcdef' => 'x', user: 'y' } }, 'abcdef')).to eq(credentials: { '[FILTERED]' => '[FILTERED]', user: '[FILTERED]' })
    end

    it 'is masked by part when the field holds several' do
      expect(redact('user=joan pass=hunter2', 'joan, hunter2')).to eq('user=[FILTERED] pass=[FILTERED]')
    end

    it 'keeps the log readable when a secret has a comma near its end' do
      expect(redact('<code>qWertyUIop,e</code><type>EG</type>', 'qWertyUIop,e')).to eq('<code>[FILTERED]</code><type>EG</type>')
    end

    it 'does not leave part of a secret visible when one contains another' do
      expect(redact('key=abcdef', %w(abc abcdef))).to eq('key=[FILTERED]')
      expect(redact('url=%3Fkey%3Dabc%252fdef', %w(abc abc/def))).to eq('url=%3Fkey%3D[FILTERED]')
    end

    it 'leaves the content alone when there is no secret' do
      [nil, '', ',', []].each { |none| expect(redact('weight=5', none)).to eq('weight=5') }
    end
  end

  it 'does not change the content itself' do
    content = { body: "Password=#{secret}", options: { password: secret } }
    expect { redact(content) }.not_to change { Marshal.load(Marshal.dump(content)) }
  end

  it 'copes with invalid characters and other encodings' do
    expect(redact("bad \xFF #{secret}")).to end_with('[FILTERED]')
    expect(redact('real error', "ab\xFFcd")).to eq('real error')
    expect(redact("key=ab\xFFcd", "ab\xFFcd")).to eq('key=[FILTERED]')
    expect(redact("caf\u00e9 key=abcd\u00e9".b, "abcd\u00e9")).to eq("caf\u00e9 key=[FILTERED]")
  end

  it 'does not raise or log the content when it can not be redacted' do
    expect(described_class.redact("Password=#{secret}") { raise ArgumentError, secret }).to eq('[content not logged, redaction failed: ArgumentError]')
    content = { password: secret }
    content[:itself] = content
    expect(described_class.redact(content)).to eq('[content not logged, redaction failed: SystemStackError]')
  end

  describe Wilbertils::LogRedactor::DebugOutput do
    it 'masks credentials in the requests that Net::HTTP prints' do
      server = TCPServer.new('127.0.0.1', 0)
      responder = Thread.new do
        client = server.accept
        client.gets('weight=1')
        client.write("HTTP/1.1 200 OK\r\nX-Auth-Token: abc\r\nSet-Cookie: id=abc; Path=/\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
        client.close
      end
      request = Net::HTTP::Post.new('/jobs?token=abc', 'X-Api-Key' => 'abc', 'Account-Number' => '123')
      request.basic_auth('me', 'pw')
      request.body = 'api_key=abc&weight=1'
      printed = StringIO.new
      http = Net::HTTP.new('127.0.0.1', server.addr[1], nil)
      http.read_timeout = 5
      http.set_debug_output(described_class.new(printed))

      expect(http.request(request).body).to eq('OK')
      expect(printed.string).to include('/jobs?token=[FILTERED] HTTP/1.1', 'X-Api-Key: [FILTERED]\r\n', 'Account-Number: 123', 'Authorization: [FILTERED]\r\n', 'api_key=[FILTERED]&weight=1', '200 OK', 'X-Auth-Token: [FILTERED]\r\n', 'Set-Cookie: [FILTERED]\r\n', 'Content-Length: 2\r\n')
      expect(printed.string).not_to include('abc')
      expect(printed.string).not_to include(['me:pw'].pack('m0'))
    ensure
      responder&.kill
      server&.close
    end

    it 'masks all of a value in a form, even if it is not encoded' do
      printed = StringIO.new
      described_class.new(printed) << 'weight=1&api_key=a\\b"c d&note=x y'.dump << "\n"
      expect(printed.string).to eq("\"weight=1&api_key=[FILTERED]&note=x y\"\n")
    end
  end
end
