# ported from lib/ruby_llm/protocols/responses/compaction.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Manual context compaction through the Responses API.
      module Compaction
        # The endpoint writes its summary on its own terms, so it takes no
        # instructions and no other model.
        MANUAL_OPTIONS = %w[at pause_after]

        def manual_compaction?(compaction : Payload) : Bool
          (compaction.keys - MANUAL_OPTIONS).empty?
        end

        def compaction_url : String
          "#{completion_url}/compact"
        end

        def render_compaction_payload(messages : Array(Message)) : Payload
          compact(json(model: request_model.id, input: render_input(messages, caching: false),
            instructions: render_instructions(messages, caching: false)))
        end

        def parse_compaction_response(response : Transport::Response) : Message
          body = response.body
          fields = body.as_h?
          unless fields && fields["object"]?.try(&.as_s?) == "response.compaction" && fields["output"]?.try(&.as_a?)
            raise Error.new("The provider returned an invalid compaction response", response: response)
          end

          Message.new(**parse_usage(fields["usage"]?), reported_cost: usage_reported_cost(fields["usage"]?),
            role: "assistant", content: "", model: request_model.id, finish_reason: "stop",
            raw_content: json_value(fields.merge({Message::COMPACTION => JSON::Any.new(Payload.new)})), raw: response)
        end
      end
    end
  end
end
