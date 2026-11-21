# Crystal-only: Transport::SSLOptions, the TLS options of `config.ssl`.

require "../spec_helper"

private alias SSLOptions = CrystalLLM::Transport::SSLOptions

private CERTIFICATE = File.join(__DIR__, "..", "fixtures", "transport", "localhost.crt")

# Accepts TLS connections with the fixture certificate and yields the port.
private def with_tls_server(& : Int32 ->) : Nil
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = CERTIFICATE
  context.private_key = File.join(File.dirname(CERTIFICATE), "localhost.key")
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while client = server.accept?
      accept_tls(client, context)
    end
  end
  begin
    yield server.local_address.port
  ensure
    server.close
  end
end

private def accept_tls(client : TCPSocket, context : OpenSSL::SSL::Context::Server) : Nil
  spawn do
    OpenSSL::SSL::Socket::Server.new(client, context, sync_close: true).close
  rescue
    nil
  ensure
    client.close rescue nil
  end
end

# Whether a TLS handshake with *options* succeeds.
private def handshake(port : Int32, options : SSLOptions) : Bool
  socket = TCPSocket.new("127.0.0.1", port)
  socket.read_timeout = 5.seconds
  hostname = options.verify_hostname? ? "localhost" : nil
  OpenSSL::SSL::Socket::Client.new(socket, context: options.to_context, sync_close: true, hostname: hostname).close
  true
rescue OpenSSL::SSL::Error
  false
ensure
  socket.try { |open| open.close rescue nil }
end

describe CrystalLLM::Transport::SSLOptions do
  it "is built from a NamedTuple of its keys by the configuration" do
    config = CrystalLLM::Configuration.new
    config.ssl = {ca_file: "/certs/internal-ca.pem", verify_hostname: false}

    config.ssl.should eq(SSLOptions.new(ca_file: "/certs/internal-ca.pem", verify_hostname: false))
  end

  it "counts as a configuration change and can be cleared" do
    config = CrystalLLM::Configuration.new
    revision = config.revision
    config.ssl = {verify: false}
    config.revision.should be > revision

    config.ssl = nil
    config.ssl.should be_nil
  end

  it "stays out of the configuration's inspect output" do
    config = CrystalLLM::Configuration.new
    config.ssl = {ca_file: "/certs/internal-ca.pem"}

    config.inspect.should_not contain("ssl")
    config.inspect.should_not contain("internal-ca")
    config.ssl.inspect.should eq("#<CrystalLLM::Transport::SSLOptions>")
  end

  it "is shared by a copy of the configuration" do
    config = CrystalLLM::Configuration.new
    config.ssl = {verify: false}

    config.dup.ssl.should eq(config.ssl)
  end

  it "verifies the certificate and the host name unless told otherwise" do
    SSLOptions.new.verify_hostname?.should be_true
    SSLOptions.new(verify_hostname: false).verify_hostname?.should be_false
    SSLOptions.new(verify: false).verify_hostname?.should be_false
  end

  it "builds an OpenSSL context from its options" do
    default = SSLOptions.new.to_context
    default.verify_mode.should eq(OpenSSL::SSL::VerifyMode::PEER)

    SSLOptions.new(verify: false).to_context.verify_mode.should eq(OpenSSL::SSL::VerifyMode::NONE)

    limited = SSLOptions.new(min_version: "TLS1_3", max_version: "TLSv1.2", ciphers: "HIGH").to_context
    limited.options.includes?(OpenSSL::SSL::Options::NO_TLS_V1_2).should be_true
    limited.options.includes?(OpenSSL::SSL::Options::NO_TLS_V1_3).should be_true
  end

  it "loads the client certificate and key it names" do
    fixtures = File.join(__DIR__, "..", "fixtures", "transport")
    options = SSLOptions.new(client_cert: File.join(fixtures, "localhost.crt"),
      client_key: File.join(fixtures, "localhost.key"), ca_path: fixtures)

    options.to_context.should be_a(OpenSSL::SSL::Context::Client)
  end

  it "refuses a TLS version it cannot set" do
    expect_raises(ArgumentError, /Unsupported TLS version "SSL3"/) { SSLOptions.new(min_version: "SSL3").to_context }
  end

  it "uses a ready context as given" do
    context = OpenSSL::SSL::Context::Client.new

    SSLOptions.new(context: context).to_context.should be(context)
  end

  it "refuses a ready context combined with other options" do
    expect_raises(ArgumentError, /cannot be combined/) do
      SSLOptions.new(context: OpenSSL::SSL::Context::Client.new, verify: false)
    end
    expect_raises(ArgumentError, /cannot be combined/) do
      CrystalLLM::Configuration.new.ssl = {context: OpenSSL::SSL::Context::Client.new, cert_store: [CERTIFICATE]}
    end
  end

  it "trusts only the certificates of a cert_store" do
    with_tls_server do |port|
      handshake(port, SSLOptions.new(cert_store: [CERTIFICATE])).should be_true
      handshake(port, SSLOptions.new(cert_store: [Dir.tempdir])).should be_false
      handshake(port, SSLOptions.new(cert_store: [Dir.tempdir], ca_file: CERTIFICATE)).should be_true
      handshake(port, SSLOptions.new).should be_false
    end
  end

  it "lets verify_mode override verify" do
    SSLOptions.new(verify: false, verify_mode: OpenSSL::SSL::VerifyMode::PEER).to_context.verify_mode
      .should eq(OpenSSL::SSL::VerifyMode::PEER)
    none = SSLOptions.new(verify_mode: OpenSSL::SSL::VerifyMode::NONE)
    none.verify_hostname?.should be_false

    with_tls_server do |port|
      handshake(port, none).should be_true
      handshake(port, SSLOptions.new(verify: false, verify_mode: OpenSSL::SSL::VerifyMode::PEER)).should be_false
    end
  end

  it "applies verify_depth" do
    with_tls_server do |port|
      handshake(port, SSLOptions.new(ca_file: CERTIFICATE, verify_depth: 0)).should be_true
    end
    expect_raises(ArgumentError, /verify_depth/) { SSLOptions.new(verify_depth: -1) }
  end

  it "takes version as both ends of the accepted range" do
    pinned = SSLOptions.new(version: "TLSv1.2").to_context
    pinned.options.includes?(OpenSSL::SSL::Options::NO_TLS_V1_3).should be_true
    pinned.options.includes?(OpenSSL::SSL::Options::NO_TLS_V1_2).should be_false

    widened = SSLOptions.new(version: "TLS1_2", max_version: "TLS1_3").to_context
    widened.options.includes?(OpenSSL::SSL::Options::NO_TLS_V1_3).should be_false

    with_tls_server do |port|
      handshake(port, SSLOptions.new(ca_file: CERTIFICATE, version: "TLS1_3")).should be_true
    end
  end
end
