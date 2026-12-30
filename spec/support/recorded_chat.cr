# Serves the responses ruby_llm recorded in its VCR cassettes, so a chat
# spec can run an upstream live example offline against a local server.
#
# The recordings live under spec/fixtures/cassettes/chat, one JSON file per
# upstream cassette (same name): the requests' method and URI and each
# response's status, content type, and body (in Base64 when it is binary,
# as AWS event streams are). Only the responses are served; the requests
# are kept to say what upstream sent.
#
#     RecordedChat.with_server("chat_citations_with_anthropic_...") do |base, requests|
#       CrystalLLM.config.anthropic_api_base = base
#       ...
#     end
require "base64"
require "json"
require "./transport_helpers"

module RecordedChat
  DIR = File.expand_path("../fixtures/cassettes/chat", __DIR__)

  # One recorded request and the response it got.
  record Interaction, method : String, uri : String, status : Int32, content_type : String?, body : Bytes

  def self.interactions(name : String) : Array(Interaction)
    JSON.parse(File.read(File.join(DIR, "#{name}.json"))).as_a.map do |entry|
      body = entry["body_base64"]?.try { |encoded| Base64.decode(encoded.as_s) } ||
             entry["body"].as_s.to_slice
      Interaction.new(entry["method"].as_s, entry["uri"].as_s, entry["status"].as_i,
        entry["content_type"]?.try(&.as_s?), body)
    end
  end

  # A handler that answers the nth request with the nth recorded response
  # whose URI does not contain any of *except* (the last one again once
  # they run out). A request for another endpoint than the recorded one
  # (the last segment of the path differs) gets a 404.
  def self.handler(name : String, except : Array(String) = [] of String) : HTTP::Server::Context, Int32 ->
    served = interactions(name).reject { |interaction| except.any? { |part| interaction.uri.includes?(part) } }
    ->(context : HTTP::Server::Context, count : Int32) do
      interaction = served[{count, served.size}.min - 1]
      if endpoint(context.request.path) == endpoint(URI.parse(interaction.uri).path)
        context.response.status_code = interaction.status
        interaction.content_type.try { |type| context.response.content_type = type }
        context.response.write(interaction.body)
      else
        context.response.status_code = 404
        context.response.print("#{context.request.path} is not the recorded #{interaction.uri}")
      end
      nil
    end
  end

  private def self.endpoint(path : String) : String
    URI.decode(path).split('/').last
  end

  # Runs a server on 127.0.0.1 that answers with the responses recorded in
  # cassette *name*, and yields its base URL and the requests received.
  def self.with_server(name : String, & : String, Array(TransportSpec::Request) ->) : Nil
    TransportSpec.with_server(handler(name)) { |base, requests| yield base, requests }
  end

  # The same server, with the global configuration pointing *provider* at
  # it (with placeholder credentials and no retries).
  def self.with_provider(provider : String, name : String, & : Array(TransportSpec::Request) ->) : Nil
    with_server(name) do |base, requests|
      configure(provider, base)
      yield requests
    end
  end

  def self.configure(provider : String, base : String, config : CrystalLLM::Configuration = CrystalLLM.config) : Nil
    config.max_retries = 0
    case provider
    when "anthropic"
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      config.anthropic_api_key = "test-key"
      config.anthropic_api_base = base
    when "bedrock"
      CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
      config.bedrock_region = "us-east-1"
      config.bedrock_api_key = "key"
      config.bedrock_secret_key = "secret"
      config.bedrock_api_base = base
    when "gemini"
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      config.gemini_api_key = "test-key"
      config.gemini_api_base = "#{base}/v1beta"
    when "mistral"
      CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
      config.mistral_api_key = "test-key"
      config.mistral_api_base = "#{base}/v1"
    when "openai"
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      config.openai_api_key = "test-key"
      config.openai_api_base = "#{base}/v1"
    when "openrouter"
      CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
      config.openrouter_api_key = "test-key"
      config.openrouter_api_base = "#{base}/api/v1"
    when "perplexity"
      CrystalLLM::Provider.register(:perplexity, CrystalLLM::Providers::Perplexity)
      config.perplexity_api_key = "test-key"
      config.perplexity_api_base = base
    when "cohere"
      CrystalLLM::Provider.register(:cohere, CrystalLLM::Providers::Cohere)
      config.cohere_api_key = "test-key"
      config.cohere_api_base = base
    when "elevenlabs"
      CrystalLLM::Provider.register(:elevenlabs, CrystalLLM::Providers::ElevenLabs)
      config.elevenlabs_api_key = "test-key"
      config.elevenlabs_api_base = base
    when "hetzner"
      CrystalLLM::Provider.register(:hetzner, CrystalLLM::Providers::Hetzner)
      config.hetzner_api_key = "test-key"
      config.hetzner_api_base = "#{base}/v1"
    when "azure"
      CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
      config.azure_api_key = "test-key"
      config.azure_api_base = "#{base}/openai/v1"
    when "xai"
      CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
      config.xai_api_key = "test-key"
      config.xai_api_base = "#{base}/v1"
    else
      raise ArgumentError.new("no recorded setup for #{provider}")
    end
  end
end
