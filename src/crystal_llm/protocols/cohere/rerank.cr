# ported from lib/ruby_llm/protocols/cohere/rerank.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Rerank methods for the Cohere v2 API integration.
      #
      # Divergence from ruby_llm: a result without a relevance score scores 0.0.
      module Rerank
        def rerank_url : String
          "v2/rerank"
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

        # Cohere returns positions and scores only, so the ranked text comes
        # back from the documents that were sent.
        def parse_rerank_response(response : Transport::Response, *, model : String?,
                                  documents : CrystalLLM::Rerank::Documents = [] of String) : CrystalLLM::Rerank
          data = response.body
          billed = Support::JSONValue.dig?(data, "meta", "billed_units")
          tokens = Support::JSONValue.dig?(data, "meta", "tokens")

          CrystalLLM::Rerank.new(
            results: parse_rerank_results(data, documents),
            model: model,
            raw: data,
            input_tokens: Support::JSONValue.integer?(
              truthy_value(Support::JSONValue.dig?(tokens, "input_tokens")) ||
              Support::JSONValue.dig?(billed, "input_tokens")),
            search_units: Support::JSONValue.integer?(Support::JSONValue.dig?(billed, "search_units"))
          )
        end

        private def parse_rerank_results(data : JSON::Any,
                                         documents : CrystalLLM::Rerank::Documents) : Array(CrystalLLM::Rerank::Result)
          json_list(Support::JSONValue.dig?(data, "results")).map do |result|
            index = Support::JSONValue.dig?(result, "index").try(&.raw).as?(Int64)
            unless index && valid_rerank_index?(index, documents)
              raise Error.new("Cohere reranking returned an invalid document index")
            end

            CrystalLLM::Rerank::Result.new(
              index: index,
              document: Support::JSONValue.string?(Support::JSONValue.dig?(result, "document", "text")) ||
                        documents[index],
              score: Support::JSONValue.float?(Support::JSONValue.dig?(result, "relevance_score")) || 0.0
            )
          end
        end

        private def valid_rerank_index?(index : Int64, documents : CrystalLLM::Rerank::Documents) : Bool
          (0..documents.size - 1).includes?(index)
        end
      end
    end
  end
end
