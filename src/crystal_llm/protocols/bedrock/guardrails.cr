# ported from lib/ruby_llm/protocols/bedrock/guardrails.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    module Bedrock
      # Moderation through an explicitly configured Bedrock guardrail.
      class Guardrails < Protocol
        POLICY_FILTERS = {
          "contentPolicy"              => %w[filters],
          "topicPolicy"                => %w[topics],
          "wordPolicy"                 => %w[customWords managedWordLists],
          "sensitiveInformationPolicy" => %w[piiEntities regexes],
          "contextualGroundingPolicy"  => %w[filters],
        }

        INTERVENTIONS = %w[BLOCKED ANONYMIZED]

        def moderate(input : ModerationInput, *, model : String?, with sources = nil,
                     provider_options : Payload = Payload.new) : Moderation
          raise ArgumentError.new("Bedrock guardrails do not accept a model") unless model.nil?

          url = @provider.as(Providers::Bedrock).guardrail_url
          attachments = Attachment.wrap(sources, config: @config)
          validate_moderation_input(input, attachments)
          payloads = (input.is_a?(Array) ? input.map(&.as(String?)) : [input]).map do |text|
            render_moderation_payload(text, attachments, provider_options)
          end
          track_usage("moderation", model_id: guardrail_model_id) do |tracker|
            responses = payloads.map do |payload|
              response = post_moderation(url, payload)
              result = parse_moderation_result(response)
              tracker.succeed_attempts(tokens: [Tokens.new.as(Tokens?)])
              {response, result}
            end
            parse_moderation_responses(responses)
          end
        end

        private def guardrail_model_id : String
          "#{@config.bedrock_guardrail_id}:#{@config.bedrock_guardrail_version}"
        end

        private def parse_moderation_responses(responses : Array({Transport::Response, Moderation::Result})) : Moderation
          single = responses.size == 1
          CrystalLLM::Moderation.new(
            id: single ? responses.first[0].headers["x-amzn-requestid"]? : nil,
            model: guardrail_model_id,
            results: responses.map(&.[1]),
            raw: single ? responses.first[0].body : JSON::Any.new(responses.map { |(response, _)| response.body })
          )
        end

        private def validate_moderation_input(input : ModerationInput, attachments : Array(Attachment)) : Nil
          unless valid_text_input?(input)
            raise ArgumentError.new("Bedrock moderation requires text or a nonempty array of texts")
          end
          if input.is_a?(Array) && !attachments.empty?
            raise ArgumentError.new("Bedrock moderation accepts image attachments with one text input at a time")
          end
          raise ArgumentError.new("Bedrock moderation requires text or an image") if input.nil? && attachments.empty?

          attachments.each do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?
          end
        end

        private def valid_text_input?(input : ModerationInput) : Bool
          !input.is_a?(Array) || !input.empty?
        end

        private def render_moderation_payload(input : String?, attachments : Array(Attachment),
                                              provider_options : Payload) : Payload
          content = input.nil? ? [] of JSON::Any : [json_value({text: {text: input}})]
          content.concat(attachments.map do |attachment|
            json_value({image: {format: attachment.mime_type.lchop("image/"), source: {bytes: attachment.encoded}}})
          end)
          json(source: "INPUT", content: content).merge(render_guardrail_options(provider_options))
        end

        private def render_guardrail_options(provider_options : Payload) : Payload
          unknown = provider_options.keys - %w[source outputScope]
          unless unknown.empty?
            raise ArgumentError.new("Bedrock moderation options only support source and outputScope: #{unknown.join(", ")}")
          end

          provider_options
        end

        private def post_moderation(url : String, payload : Payload) : Transport::Response
          @connection.post(url, payload.to_json, usage: @usage_tracker)
        end

        private def parse_moderation_result(response : Transport::Response) : Moderation::Result
          data = response.body.as_h?
          unless data && %w[NONE GUARDRAIL_INTERVENED].includes?(Support::JSONValue.string?(data["action"]?))
            raise Error.new("Bedrock moderation returned no recognized verdict", response: response)
          end

          categories = Converse.json_list(data["assessments"]?).flat_map { |assessment| parse_moderation_categories(assessment) }
          CrystalLLM::Moderation::Result.new(
            flagged: Support::JSONValue.string?(data["action"]?) == "GUARDRAIL_INTERVENED", categories: categories.uniq,
            category_scores: {} of String => Float64
          )
        end

        private def parse_moderation_categories(assessment : JSON::Any) : Array(String)
          POLICY_FILTERS.flat_map do |policy, groups|
            groups.flat_map do |group|
              Converse.json_list(Support::JSONValue.dig?(assessment, policy, group)).compact_map do |filter|
                next unless INTERVENTIONS.includes?(Support::JSONValue.string?(Support::JSONValue.dig?(filter, "action")))

                Support::JSONValue.string?(Support::JSONValue.dig?(filter, "name")) ||
                  Support::JSONValue.string?(Support::JSONValue.dig?(filter, "type")) || "#{policy}.#{group}"
              end
            end
          end
        end
      end
    end
  end
end
