# ported from lib/ruby_llm/protocols/chat_completions/rerank.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # The Jina-style rerank endpoint several OpenAI-compatible providers
      # serve: OpenRouter at /api/v1/rerank and GPUStack at /v1/rerank,
      # with identical request and response shapes.
      #
      # Divergence from ruby_llm: a result without a relevance score scores 0.0.
      module Rerank
        def rerank_url : String
          "rerank"
        end

        def render_rerank_payload(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?,
                                  top_n : Int32? = nil, provider_options : Payload = Payload.new) : Payload
          compact(json(
            model: model,
            query: query,
            documents: documents,
            top_n: top_n
          )).merge(provider_options)
        end

        def parse_rerank_response(response : Transport::Response, *, model : String?,
                                  documents : CrystalLLM::Rerank::Documents = [] of String) : CrystalLLM::Rerank
          data = response.body
          usage = Support::JSONValue.dig?(data, "usage").try(&.as_h?) || {} of String => JSON::Any

          CrystalLLM::Rerank.new(
            results: parse_rerank_results(data, documents),
            model: Support::JSONValue.string?(Support::JSONValue.dig?(data, "model")) || model,
            raw: data,
            input_tokens: Support::JSONValue.integer?(usage["total_tokens"]?),
            reported_cost: Support::JSONValue.float?(usage["cost"]?)
          )
        end

        private def parse_rerank_results(data : JSON::Any,
                                         documents : CrystalLLM::Rerank::Documents = [] of String) : Array(CrystalLLM::Rerank::Result)
          json_list(Support::JSONValue.dig?(data, "results")).map do |result|
            index = Support::JSONValue.dig?(result, "index").try(&.raw).as?(Int64)
            unless index && valid_rerank_index?(index, documents)
              raise Error.new("Rerank endpoint returned an invalid document index")
            end

            CrystalLLM::Rerank::Result.new(
              index: index,
              document: rerank_document(Support::JSONValue.dig?(result, "document")) || documents[index],
              score: Support::JSONValue.float?(Support::JSONValue.dig?(result, "relevance_score")) || 0.0
            )
          end
        end

        private def rerank_document(document : JSON::Any?) : String?
          Support::JSONValue.string?(document.try(&.as_h?) ? Support::JSONValue.dig?(document, "text") : document)
        end

        private def valid_rerank_index?(index : Int64, documents : CrystalLLM::Rerank::Documents) : Bool
          (0..documents.size - 1).includes?(index)
        end
      end
    end
  end
end
