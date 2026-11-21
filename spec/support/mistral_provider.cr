# Helpers for the specs of the Mistral provider and its protocols: a
# configured `Providers::Mistral`, a local server to answer it, and protocols
# whose private helpers a spec can call.
#
#     MistralSpec.with_server(FakeLLM.json({choices: [...]})) do |provider, requests|
#       provider.complete(messages, tools: MistralSpec.tools, temperature: nil, model: MistralSpec.model)
#     end
require "./fake_provider"

module MistralSpec
  alias Payload = CrystalLLM::Protocol::Payload

  # Defines `probe_<name>` for each private helper named.
  macro expose(*names)
    {% for name in names %}
      def probe_{{ name.id }}(*args, **options)
        {{ name.id }}(*args, **options)
      end
    {% end %}
  end

  # Mistral's Chat Completions dialect, batches included, with its private
  # helpers callable.
  class ChatCompletions < CrystalLLM::Providers::Mistral::ChatCompletionsWithBatches
    MistralSpec.expose render_messages, render_message_content, normalize_finish_reason, normalize_required_tool_choice,
      build_thinking_blocks, append_formatted_content, prompt_cache_params, reference_citations,
      mistral_batch_request, parse_batch_response, parse_batch_result, render_upload_payload
  end

  # Mistral's Conversations protocol with its private helpers callable.
  class Conversations < CrystalLLM::Providers::Mistral::Conversations
    MistralSpec.expose render_entries
  end

  # Mistral's Files API with its private helpers callable.
  class Files < CrystalLLM::Protocols::Mistral::Files
    MistralSpec.expose render_upload_payload
  end

  # A configuration with a Mistral key, pointed at *api_base*, retrying once
  # without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.mistral_api_key = "test-key"
    config.mistral_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::Mistral
    CrystalLLM::Providers::Mistral.new(config)
  end

  # A registry entry. *capabilities* are the ones the model has.
  def self.model(id : String = "mistral-small-latest", *,
                 capabilities : Array(String) = [] of String) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "mistral", capabilities: capabilities)
  end

  def self.chat_completions(model : CrystalLLM::Model? = self.model,
                            provider : CrystalLLM::Provider = self.provider) : ChatCompletions
    ChatCompletions.new(provider, model)
  end

  def self.conversations(model : CrystalLLM::Model? = self.model,
                         provider : CrystalLLM::Provider = self.provider) : Conversations
    Conversations.new(provider, model)
  end

  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.assistant(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "assistant", content: content)
  end

  # Wire data, as a protocol reads it.
  def self.json(value) : JSON::Any
    CrystalLLM::Support::JSONValue.any(value)
  end

  # A parsed response, as a protocol receives one.
  def self.response(body, *, status : Int32 = 200) : CrystalLLM::Transport::Response
    CrystalLLM::Transport::Response.new(status: status, body: body.is_a?(String) ? body : json(body))
  end

  # A stream of server-sent events that does not end in `[DONE]`.
  def self.events(*events, named : Bool = false) : FakeLLM::Reply
    body = String.build do |io|
      events.each do |event|
        data = event.to_json
        io << "event: " << JSON.parse(data)["type"].as_s << "\n" if named
        io << "data: " << data << "\n\n"
      end
    end
    FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # configured for it and the requests received so far.
  def self.with_server(*replies : FakeLLM::Reply,
                       & : CrystalLLM::Providers::Mistral, Array(TransportSpec::Request) ->) : Nil
    list = replies.to_a
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = list[{count, list.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) { |base, requests| yield provider(config("#{base}/v1")), requests }
  end
end
