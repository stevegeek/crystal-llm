# ported from lib/ruby_llm/providers/vertexai/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Models methods for the Vertex AI integration
      module Models
        def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                  provider_model : Model? = nil) : Model?
          source = models_dev_by_key["gemini:#{model_id}"]?
          Model.new(source.to_h.merge({"provider" => JSON::Any.new("vertexai")})) if source
        end

        # Google models the publisher catalog omits in some regions while still
        # serving them there. Every id must be callable in at least one region;
        # ids that answer nowhere do not belong here.
        KNOWN_GOOGLE_MODELS = %w[
          gemini-2.5-flash-lite
          gemini-2.5-pro
          gemini-2.5-flash
          gemini-2.0-flash-lite-001
          gemini-2.0-flash-001
          gemini-1.5-pro-002
          gemini-1.5-pro
          gemini-pro
          gemini-pro-vision
          gemini-embedding-001
          text-embedding-005
          text-embedding-004
          text-multilingual-embedding-002
        ]

        # Cloud Text-to-Speech voice models, which no publisher catalog lists.
        # Each id is the model part of its voice names: en-US-Chirp3-HD-Charon.
        TEXT_TO_SPEECH_MODELS = {"Chirp3-HD" => "Chirp 3: HD"}

        # Every publisher with models Vertex AI serves as a service. The rest
        # of the Model Garden is deploy-it-yourself and not callable directly.
        PUBLISHERS = %w[google anthropic mistralai meta deepseek-ai qwen openai moonshotai zai-org]

        # Vertex AI serves a different slice of the catalog in each location and
        # neither of these is a superset of the other, so a listing unions them.
        CATALOG_LOCATIONS = %w[global us-central1]

        # The configured location has to answer: without it we would report a
        # catalog the caller cannot reach. A supplementary location is a bonus,
        # so a failure there is a warning and the rest of the union stands.
        def list_models : Array(Model)
          fetched = [] of Model
          counts = {} of String => Int32

          catalog_connections.each do |location, connection|
            models = location_models(connection)
            counts[location] = models.size
            fetched.concat(models)
          rescue error
            raise error if location == configured_location

            CrystalLLM.logger.warn do
              "Skipping the Vertex AI catalog at #{location}: #{error.class}: #{error.message}"
            end
          end

          models = fetched.uniq(&.id)
          log_catalog(counts, models)

          models + build_known_models(models.map(&.id)) + text_to_speech_models
        end

        private def configured_location : String
          @config.vertexai_location.to_s
        end

        # The location lives in the host, so locations sharing one api base,
        # as they do behind a custom vertexai_api_base, are one catalog.
        private def catalog_connections : Hash(String, Transport::Connection)
          ([configured_location] + CATALOG_LOCATIONS)
            .uniq { |location| vertexai.api_base_for(location) }
            .to_h { |location| {location, connection_for(location)} }
        end

        private def connection_for(location : String) : Transport::Connection
          return @connection if location == configured_location

          vertexai.signed_connection(vertexai.api_base_for(location))
        end

        private def log_catalog(counts : Hash(String, Int32), models : Array(Model)) : Nil
          per_location = counts.map { |location, count| "#{location} (#{count})" }.join(", ")
          CrystalLLM.logger.info { "Fetched the Vertex AI catalog from #{per_location}: #{models.size} models" }
        end

        # A publisher with nothing to offer in a region answers 200 with an
        # empty list, so any error here is infrastructure, not an empty
        # catalog. Reporting a partial catalog as a success would drop the
        # missing publishers from the registry.
        private def location_models(connection : Transport::Connection) : Array(Model)
          failures = [] of String
          models = PUBLISHERS.flat_map do |publisher|
            publisher_models(publisher, connection)
          rescue error
            failures << "#{publisher} (#{error.class}: #{error.message})"
            [] of Model
          end

          raise Error.new("Could not fetch the Vertex AI catalog for #{failures.join(", ")}") unless failures.empty?

          models
        end

        private def publisher_models(publisher : String, connection : Transport::Connection) : Array(Model)
          catalog(publisher, connection).compact_map { |model_data| build_publisher_model(publisher, model_data) }
        end

        # MaaS models are called as publisher/name through the OpenAI-compatible
        # endpoint; directly served models by their bare catalog name.
        private def build_publisher_model(publisher : String, model_data : JSON::Any) : Model?
          name = Support::JSONValue.string?(dig(model_data, "name")).to_s.split('/').last? || ""
          return if deployable?(model_data)

          if name.ends_with?("-maas")
            build_model_from_api_data(model_data, "#{publisher}/#{name}")
          elsif served_directly?(publisher, name)
            build_model_from_api_data(model_data, name)
          end
        end

        # Deploy-it-yourself Model Garden cards expose deploy actions; managed
        # services Vertex AI serves on our behalf never do.
        private def deployable?(model_data : JSON::Any) : Bool
          actions = dig(model_data, "supportedActions").try(&.as_h?) || {} of String => JSON::Any
          actions.has_key?("deploy") || actions.has_key?("multiDeployVertex") || actions.has_key?("deployGke")
        end

        # Among the managed models, which publishers we route by bare name, and
        # for Google (whose catalog is a grab-bag of vision, media, and AutoML
        # products) which of those names are chat, embedding, or Lyria music
        # models.
        private def served_directly?(publisher : String, name : String) : Bool
          case publisher
          when "google"    then name.matches?(/\Agemini|embedding|\Alyria/)
          when "anthropic" then true
          when "mistralai" then VertexAI::Mistral::MODELS.matches?(name)
          else                  false
          end
        end

        private def catalog(publisher : String, connection : Transport::Connection) : Array(JSON::Any)
          models = [] of JSON::Any
          page_token = nil

          loop do
            token = page_token
            project = @config.vertexai_project_id.to_s
            response = connection.get("publishers/#{publisher}/models") do |request|
              request.headers["x-goog-user-project"] = project
              request.params["pageSize"] = "100"
              request.params["pageToken"] = token if token
            end

            models.concat(json_list(dig(response.body, "publisherModels")))
            page_token = Support::JSONValue.string?(dig(response.body, "nextPageToken"))
            break unless page_token
          end

          models.reject { |model_data| Support::JSONValue.string?(dig(model_data, "launchStage")) == "DEPRECATED" }
        end

        private def build_known_models(fetched_ids : Array(String)) : Array(Model)
          (KNOWN_GOOGLE_MODELS - fetched_ids).map do |model_id|
            Model.build(
              id: model_id,
              name: model_id,
              provider: @provider.slug,
              family: determine_model_family(model_id),
              capabilities: extract_capabilities(model_id),
              metadata: {"source" => JSON::Any.new("known_models")}
            )
          end
        end

        private def text_to_speech_models : Array(Model)
          TEXT_TO_SPEECH_MODELS.map do |model_id, name|
            Model.build(
              id: model_id,
              name: name,
              provider: @provider.slug,
              family: "chirp",
              modalities: Model::Modalities.new(input: %w[text], output: %w[audio]),
              capabilities: %w[speech_generation],
              metadata: {"source" => JSON::Any.new("cloud_text_to_speech")}
            )
          end
        end

        private def build_model_from_api_data(model_data : JSON::Any, model_id : String) : Model
          metadata = {
            "version_id"               => dig(model_data, "versionId"),
            "open_source_category"     => dig(model_data, "openSourceCategory"),
            "launch_stage"             => dig(model_data, "launchStage"),
            "supported_actions"        => dig(model_data, "supportedActions"),
            "publisher_model_template" => dig(model_data, "publisherModelTemplate"),
          }.transform_values { |value| value || JSON::Any.new(nil) }
          Model.build(
            id: model_id,
            name: model_id,
            provider: @provider.slug,
            family: determine_model_family(model_id),
            modalities: model_id.starts_with?("lyria") ? music_modalities(model_id) : nil,
            capabilities: extract_capabilities(Support::JSONValue.string?(dig(model_data, "name"))),
            metadata: metadata
          )
        end

        private def determine_model_family(model_id : String) : String
          case model_id
          when /^claude.*haiku/  then "claude-haiku"
          when /^claude.*sonnet/ then "claude-sonnet"
          when /^claude.*opus/   then "claude-opus"
          when /^claude/         then "claude"
          when /^meta\//         then "llama"
          when /^deepseek-ai\//  then "deepseek"
          when /^qwen\//         then "qwen"
          when /^moonshotai\//   then "kimi"
          when /^zai-org\//      then "glm"
          when /^openai\//       then "gpt-oss"
          when /^google\//       then "gemma"
          when /^codestral/      then "codestral"
          when /^mi(ni)?stral/   then "mistral"
          when /^gemini-2\.\d+/  then "gemini-2"
          when /^gemini-1\.\d+/  then "gemini-1.5"
          when /^text-embedding/ then "text-embedding"
          when /^lyria/          then "lyria"
          when /bison/           then "palm"
          else                        "gemini"
          end
        end

        # Lyria 2 turns a prompt into audio; Lyria 3 also reads images and
        # writes its lyrics or a description beside the audio.
        private def music_modalities(model_id : String) : Model::Modalities
          if Protocols::VertexAI::MusicPrediction::MODELS.includes?(model_id)
            Model::Modalities.new(input: %w[text], output: %w[audio])
          else
            Model::Modalities.new(input: %w[text image], output: %w[text audio])
          end
        end

        private def extract_capabilities(name : String?) : Array(String)
          return [] of String if name.to_s.split('/').last.starts_with?("lyria")

          name.to_s.matches?(/ocr|embedding/) ? %w[streaming] : %w[streaming function_calling]
        end
      end
    end
  end
end
