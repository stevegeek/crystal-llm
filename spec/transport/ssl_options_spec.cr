require "../spec_helper"

private alias SSLOptions = CrystalLLM::Transport::SSLOptions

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

    SSLOptions.new(context: context, verify: false).to_context.should be(context)
  end
end
