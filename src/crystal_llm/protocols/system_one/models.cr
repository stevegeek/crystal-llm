# ported from lib/ruby_llm/protocols/system_one/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class SystemOne < Protocol
      # :nodoc:
      module Models
        def models_url : String
          "v1/models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          entries = Support::JSONValue.dig?(response.body, "models").try(&.as_a?) || [] of JSON::Any
          entries.map do |entry|
            name = Support::JSONValue.string?(Support::JSONValue.dig?(entry, "name")).to_s
            Model.build(
              id: name, name: name, provider: slug,
              created_at: Support::JSONValue.string?(Support::JSONValue.dig?(entry, "release_date")),
              modalities: Model::Modalities.new(input: ["text"], output: ["judgment"]),
              capabilities: ["judgment"],
              metadata: compact(json(description: Support::JSONValue.dig?(entry, "description")))
            )
          end
        end
      end
    end
  end
end
