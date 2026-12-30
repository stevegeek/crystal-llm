# ported from lib/ruby_llm/protocols/vertexai/ranking.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module VertexAI
      # Vertex AI Search's Discovery Engine ranking API.
      #
      # Divergence from ruby_llm: a record without a score reads as 0.0, the
      # value proto3 JSON leaves out (ruby_llm: nil), since
      # `Rerank::Result#score` is a number.
      class Ranking < Protocol
        def initialize(provider : Provider, model : Model? = nil)
          super
          @connection = (provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).ranking_connection
        end

        def rerank_url : String
          "#{(@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).ranking_config}:rank"
        end

        def render_rerank_payload(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?,
                                  top_n : Int32? = nil, provider_options : Payload = Payload.new) : Payload
          unless documents.all?(String)
            raise ArgumentError.new("Vertex AI Search reranking documents must be text")
          end

          records = documents.each_with_index.map { |document, index| {id: index.to_s, content: document} }.to_a
          compact(json(model: model, query: query, records: records, topN: top_n)).merge(provider_options)
        end

        def parse_rerank_response(response : Transport::Response, *, model : String?,
                                  documents : CrystalLLM::Rerank::Documents = [] of String) : Rerank
          seen = Set(Int32).new
          records = Support::JSONValue.dig?(response.body, "records")
          results = (records.try { |list| list.as_a? || [list] } || [] of JSON::Any).map do |record|
            index = ranking_index(record, documents)
            unless seen.add?(index)
              raise Error.new("Vertex AI Search returned a duplicate document id", response: response)
            end

            score = Support::JSONValue.float?(Support::JSONValue.dig?(record, "score")) || 0.0
            Rerank::Result.new(index: index, document: documents[index], score: score)
          end
          Rerank.new(results: results, model: model, raw: response.body)
        end

        private def ranking_index(record : JSON::Any, documents : CrystalLLM::Rerank::Documents) : Int32
          id = Support::JSONValue.dig?(record, "id").try(&.as_s?)
          position = id.to_i? if id && id.matches?(/\A(?:0|[1-9]\d*)\z/)
          unless position && position < documents.size
            raise Error.new("Vertex AI Search returned an invalid document id")
          end

          position
        end
      end
    end
  end
end
