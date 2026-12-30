# ported from lib/ruby_llm/protocols/copilot.rb @ ruby_llm 2.3.0
#
# Divergences from ruby_llm:
# - The payload and the runtime's answer have String keys.
# - The provider is a `Copilot::Host`, which runs the step.
require "json"
require "random/secure"
require "./acp"
require "./chat_completions/tools"
require "./copilot/exchange"
require "./copilot/session"

module CrystalLLM
  module Protocols
    # One turn in a fresh Copilot CLI session. The CrystalLLM chat owns
    # history, local tool execution, approvals and continuation.
    #
    # :nodoc:
    class Copilot < Protocol
      # What the protocol asks of its provider: to run one step, yielding
      # the answer's text as it arrives. It returns `{"text" => ...}`, or
      # `{"call" => name, "arguments" => {...}}`. ruby_llm duck-types it.
      module Host
        abstract def run_step(payload : Protocol::Payload, &block : String ->) : Hash(String, JSON::Any)
      end

      # Model IDs belong to the signed-in user and stay out of the shared registry.
      def list_models : Array(Model)
        [] of Model
      end

      def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                         stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                         thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                         tool_prefs : Payload? = nil) : Payload
        unsupported = ACP.unsupported_options(tool_prefs, temperature: temperature,
          max_output_tokens: max_output_tokens, schema: schema, thinking: thinking, citations: citations,
          caching: caching)
        raise ArgumentError.new("Unsupported Copilot options: #{unsupported.join(", ")}") unless unsupported.empty?
        raise ArgumentError.new("Copilot only accepts text") if messages.any? { |message| !message.attachments.empty? }

        instructions, history = messages.partition { |message| message.role == "system" }
        json(model: model.id, stream: stream, instructions: instructions.map(&.content).join("\n\n"),
          transcript: ACP.render_transcript(history).to_json,
          tools: tools.map { |name, tool| render_tool(name, tool) })
      end

      def stream_response(payload : Payload, additional_headers : Headers = Headers.new, &block : Chunk ->) : Message
        run(payload, additional_headers, block)
      end

      private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
        run(payload, additional_headers, nil)
      end

      private def run(payload : Payload, headers : Headers, block : ChunkHandler?) : Message
        raise ArgumentError.new("Copilot does not accept HTTP headers") unless headers.empty?

        index = 0
        streamed = String::Builder.new
        answer = @provider.as(Host).run_step(payload) do |text|
          streamed << text
          block.try(&.call(Chunk.new(role: :assistant, content: text, model: model.try(&.id), index: index)))
          index += 1
        end
        parse_answer(answer, payload["tools"].as_a, streamed.to_s)
      end

      private def render_tool(name : String, tool : Tool) : Payload
        json(name: name, description: tool.description.to_s,
          input_schema: ChatCompletions::Tools.parameters_schema_for(tool))
      end

      private def parse_answer(answer : Hash(String, JSON::Any), tools : Array(JSON::Any), streamed : String) : Message
        name = answer["call"]?.try(&.as_s?)
        arguments = answer["arguments"]?.try(&.as_h?)
        if name && arguments && tools.any? { |tool| tool["name"] == name }
          call = ToolCall.new(id: "call_#{Random::Secure.hex(12)}", name: name, arguments: arguments)
          return Message.new(role: :assistant, model: model.try(&.id), content: streamed, tool_calls: [call],
            finish_reason: "tool_calls")
        end

        text = answer["text"]?.try(&.as_s?)
        raise Error.new("Invalid response from the Copilot CLI") if text.nil? || text.empty?

        Message.new(role: :assistant, model: model.try(&.id), content: text, finish_reason: "stop")
      end
    end
  end
end
