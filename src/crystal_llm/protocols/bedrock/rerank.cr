# ported from lib/ruby_llm/protocols/bedrock/rerank.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module Bedrock
      # Bedrock's document reranking API, for text and JSON documents.
      class Rerank < Protocol
        def rerank(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?, top_n : Int32? = nil,
                   provider_options : Payload = Payload.new) : CrystalLLM::Rerank
          track_usage("rerank") do
            payload = render_rerank_payload(query, documents, model: model, top_n: top_n,
              provider_options: provider_options)
            pages = rerank_pages(payload)
            parse_rerank_pages(pages, model: model, documents: documents)
          end
        end

        def render_rerank_payload(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?,
                                  top_n : Int32? = nil, provider_options : Payload = Payload.new) : Payload
          payload = json(
            queries: [{type: "TEXT", textQuery: {text: query}}],
            sources: documents.map { |document| render_rerank_source(document) },
            rerankingConfiguration: {
              type:                          "BEDROCK_RERANKING_MODEL",
              bedrockRerankingConfiguration: {
                modelConfiguration: {modelArn: @provider.as(Providers::Bedrock).rerank_model_arn(model.to_s)},
                numberOfResults:    top_n || documents.size,
              },
            }
          )
          Support::Utils.deep_merge(payload, provider_options)
        end

        private def render_rerank_source(document : CrystalLLM::Rerank::Document) : JSON::Any
          content = case document
                    in String then json_value({type: "TEXT", textDocument: {text: document}})
                    in Hash   then json_value({type: "JSON", jsonDocument: document})
                    end
          json_value({type: "INLINE", inlineDocumentSource: content})
        end

        private def rerank_pages(payload : Payload) : Array(JSON::Any)
          pages = [] of JSON::Any
          seen = [] of String
          loop do
            response = post_rerank(payload)
            @usage_tracker.try(&.succeed_attempts(tokens: [Tokens.new.as(Tokens?)]))
            pages << response.body
            token = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "nextToken"))
            break if token.nil? || token.empty?
            if seen.includes?(token)
              raise Error.new("Bedrock reranking returned a repeated pagination token", response: response)
            end

            seen << token
            payload = payload.merge({"nextToken" => JSON::Any.new(token)})
          end
          pages
        end

        private def post_rerank(payload : Payload) : Transport::Response
          @provider.as(Providers::Bedrock).agent_connection.post("/rerank", payload.to_json, usage: @usage_tracker)
        end

        private def parse_rerank_pages(pages : Array(JSON::Any), *, model : String?,
                                       documents : CrystalLLM::Rerank::Documents) : CrystalLLM::Rerank
          results = pages.flat_map do |page|
            Converse.json_list(Support::JSONValue.dig?(page, "results")).map do |item|
              index = Support::JSONValue.dig?(item, "index").try(&.raw)
              unless index.is_a?(Int64) && (0...documents.size).includes?(index)
                raise Error.new("Bedrock reranking returned an invalid document index")
              end

              CrystalLLM::Rerank::Result.new(index: index, document: documents[index],
                score: Support::JSONValue.float?(Support::JSONValue.dig?(item, "relevanceScore")) || 0.0)
            end
          end
          raise Error.new("Bedrock reranking returned a duplicate document index") unless results.uniq(&.index) == results

          CrystalLLM::Rerank.new(results: results, model: model, raw: pages.size == 1 ? pages.first : JSON::Any.new(pages))
        end
      end
    end
  end
end
