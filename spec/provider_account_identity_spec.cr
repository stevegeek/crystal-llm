# ported from spec/ruby_llm/provider_account_identity_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

private alias Providers = CrystalLLM::Providers

# The account *provider_class* names for a configuration the block fills in.
private def identity(provider_class : CrystalLLM::Provider.class, & : CrystalLLM::Configuration ->) : String?
  config = CrystalLLM::Configuration.new
  yield config
  provider_class.new(config).account_identity
end

private class RotatingCredentials < Providers::Bedrock::CredentialProvider
  def credentials : Providers::Bedrock::Credentials
    raise "credentials are not needed to name the bucket"
  end
end

describe CrystalLLM::Provider do
  {% for account in [
                      {Providers::OpenAI, %w[openai_api_key openai_api_base openai_organization_id openai_project_id]},
                      {Providers::Anthropic, %w[anthropic_api_key anthropic_api_base]},
                      {Providers::Gemini, %w[gemini_api_key gemini_api_base]},
                      {Providers::OpenRouter, %w[openrouter_api_key openrouter_api_base]},
                      {Providers::XAI, %w[xai_api_key xai_api_base]},
                      {Providers::DeepSeek, %w[deepseek_api_key deepseek_api_base]},
                    ] %}
    {% provider, options = account %}
    {% key = options[0].id %}
    it "identifies a #{ {{ provider }}.display_name } account by its API key and endpoint" do
      account = identity({{ provider }}) { |config| config.{{ key }} = "sk-one" }.not_nil!

      account.should match(/\A[0-9a-f]{64}\z/)
      account.should_not contain("sk-one")
      identity({{ provider }}) { |config| config.{{ key }} = "sk-one" }.should eq(account)
      identity({{ provider }}) { |config| config.{{ key }} = "sk-two" }.should_not eq(account)
      {% for option in options[1..] %}
        identity({{ provider }}) do |config|
          config.{{ key }} = "sk-one"
          config.{{ option.id }} = "https://other.test"
        end.should_not eq(account)
      {% end %}
    end
  {% end %}

  it "tells apart accounts behind a gateway by the request headers that reach it" do
    gateway = ->(headers : Hash(String, String)?) do
      identity(Providers::OpenAI) do |config|
        config.openai_api_key = "sk-gateway"
        config.openai_api_base = "https://gateway.test/v1"
        config.request_headers = headers if headers
      end
    end
    account = gateway.call({"X-Gateway-Key" => "tenant-one"}).not_nil!

    account.should_not contain("tenant-one")
    gateway.call({"x-gateway-key" => "tenant-one"}).should eq(account)
    gateway.call({"X-Gateway-Key" => "tenant-two"}).should_not eq(account)
    gateway.call(nil).should_not eq(account)
  end

  it "identifies an Azure resource whichever credential signs its requests" do
    azure = ->(base : String, key : String?, token : String?) do
      identity(Providers::Azure) do |config|
        config.azure_api_base = base
        config.azure_api_key = key
        config.azure_ai_auth_token = token
      end
    end
    base = "https://tenant.openai.azure.com"
    account = azure.call(base, "key-one", nil).not_nil!

    account.should match(/\A[0-9a-f]{64}\z/)
    azure.call("#{base}/openai/v1", "key-two", nil).should eq(account)
    azure.call(base, nil, "rotating-token").should eq(account)
    azure.call("https://other.openai.azure.com", "key-one", nil).should_not eq(account)
  end

  it "identifies Vertex AI uploads by the bucket that holds them" do
    vertex = ->(bucket : String?, location : String, credentials : String?) do
      identity(Providers::VertexAI) do |config|
        config.vertexai_project_id = "one"
        config.vertexai_location = location
        config.vertexai_credentials = credentials
        config.vertexai_batch_gcs_uri = bucket
      end
    end
    account = vertex.call("gs://bucket/crystal_llm", "global", nil).not_nil!

    account.should match(/\A[0-9a-f]{64}\z/)
    vertex.call("gs://bucket/crystal_llm", "europe-west4", %({"key":"rotated"})).should eq(account)
    vertex.call("gs://other/crystal_llm", "global", nil).should_not eq(account)
    vertex.call(nil, "global", nil).should be_nil
  end

  it "identifies Bedrock uploads by the bucket that holds them" do
    keys = ->(bucket : String?) do
      identity(Providers::Bedrock) do |config|
        config.bedrock_region = "us-west-2"
        config.bedrock_api_key = "AKIAONE"
        config.bedrock_secret_key = "secret"
        config.bedrock_batch_s3_uri = bucket
      end
    end
    account = keys.call("s3://bucket/crystal_llm").not_nil!
    rotating = identity(Providers::Bedrock) do |config|
      config.bedrock_region = "eu-west-1"
      config.bedrock_session_token = "rotating"
      config.bedrock_credential_provider = RotatingCredentials.new
      config.bedrock_batch_s3_uri = "s3://bucket/crystal_llm"
    end

    account.should match(/\A[0-9a-f]{64}\z/)
    rotating.should eq(account)
    keys.call("s3://other/crystal_llm").should_not eq(account)
    keys.call(nil).should be_nil
  end

  it "leaves the account unnamed for providers that do not reuse stored uploads" do
    identity(Providers::Mistral) { |config| config.mistral_api_key = "sk-one" }.should be_nil
  end
end
