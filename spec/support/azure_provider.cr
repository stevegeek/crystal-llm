# Helpers for the specs of the Azure provider and its protocols: a configured
# `Providers::Azure`, a local server to answer it, and protocols whose
# private helpers a spec can call.
#
#     AzureSpec.with_server(FakeLLM.json({data: [...]})) do |base, requests|
#       CrystalLLM.paint("A ruby", model: "gpt-image-2", provider: :azure)
#     end
require "./fake_provider"
require "../protocols/audio_helper"

# Spec-only: Provider's private protocol resolution, which the specs of
# ruby_llm call with `send`.
class CrystalLLM::Providers::Azure
  def spec_resolve_protocol(name : String | Symbol | Nil, model : CrystalLLM::Model?,
                            request : Request = Request.new) : CrystalLLM::Protocol.class
    resolve_protocol(name, model, request)
  end
end

module AzureSpec
  alias Payload = CrystalLLM::Protocol::Payload

  # Defines `probe_<name>` for each private helper named.
  macro expose(*names)
    {% for name in names %}
      def probe_{{ name.id }}(*args, **options)
        {{ name.id }}(*args, **options)
      end
    {% end %}
  end

  # Azure's Chat Completions dialect, batches included, with its private
  # helpers callable.
  class ChatCompletions < CrystalLLM::Providers::Azure::ChatCompletionsWithBatches
    AzureSpec.expose parse_completion_body, build_chunk, render_image_payload, batch_endpoint, batch_create_url,
      batch_url
  end

  # Azure's Responses dialect with its private helpers callable.
  class Responses < CrystalLLM::Providers::Azure::Responses
    AzureSpec.expose parse_completion_body, render_image_payload, render_content, provider_file_upload_options
  end

  # Azure's Cohere endpoints with their private helpers callable.
  class Cohere < CrystalLLM::Providers::Azure::Cohere
    AzureSpec.expose separate_image_embeddings?
  end

  # Azure's Files API with its private helpers callable.
  class Files < CrystalLLM::Protocols::Azure::Files
    AzureSpec.expose files_url
  end

  # A configuration for Azure at *api_base*, retrying once without waiting.
  def self.config(api_base : String? = "https://res.services.ai.azure.com", *, api_key : String? = "azure-key",
                  auth_token : String? = nil, protocol : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.azure_api_base = api_base
    config.azure_api_key = api_key
    config.azure_ai_auth_token = auth_token
    config.azure_protocol = protocol
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(api_base : String? = "https://res.services.ai.azure.com", **options) : CrystalLLM::Providers::Azure
    CrystalLLM::Providers::Azure.new(config(api_base, **options))
  end

  # Configures the global configuration for Azure at *api_base*, as the
  # entry points read it.
  def self.configure(api_base : String, *, api_key : String? = "test-key", auth_token : String? = nil,
                     protocol : String? = nil) : Nil
    CrystalLLM.configure do |config|
      config.azure_api_base = api_base
      config.azure_api_key = api_key
      config.azure_ai_auth_token = auth_token
      config.azure_protocol = protocol
      config.max_retries = 1
      config.retry_interval = 0.0
      config.retry_interval_randomness = 0.0
    end
  end

  # A registry entry, as ruby_llm's specs stub one with `instance_double`.
  def self.model(id : String, *, family : String? = nil) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "azure", family: family)
  end

  def self.chat_completions(api_base : String = "https://res.services.ai.azure.com",
                            model : CrystalLLM::Model? = nil, **options) : ChatCompletions
    ChatCompletions.new(provider(api_base, **options), model)
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  # Wire data, as a protocol reads it.
  def self.json(value) : JSON::Any
    CrystalLLM::Support::JSONValue.any(value)
  end

  # A parsed response, as a protocol receives one.
  def self.response(body, *, status : Int32 = 200,
                    headers : Hash(String, String) = {} of String => String) : CrystalLLM::Transport::Response
    http = HTTP::Headers.new
    headers.each { |name, value| http[name] = value }
    CrystalLLM::Transport::Response.new(status: status, body: body.is_a?(String) ? JSON::Any.new(body) : json(body),
      headers: http)
  end

  # The fixture paths of ruby_llm's specs.
  FIXTURES = File.expand_path("../fixtures", __DIR__)

  def self.image_path : String
    File.join(FIXTURES, "ruby.png")
  end

  # The names of the form fields of a multipart body, the file's included.
  def self.field_names(body : String) : Array(String)
    body.scan(/(?<!file)name="([^"]+)"/).map(&.[1])
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields its base
  # URL and the requests received so far.
  def self.with_server(*replies : FakeLLM::Reply, & : String, Array(TransportSpec::Request) ->) : Nil
    list = replies.to_a
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = list[{count, list.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) { |base, requests| yield base, requests }
  end
end
