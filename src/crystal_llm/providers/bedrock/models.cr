# ported from lib/ruby_llm/providers/bedrock/models.rb @ ruby_llm 2.2.3
require "json"
require "uri"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      # Models methods for AWS Bedrock.
      #
      # Divergence: ruby_llm's `module_function` makes every helper callable
      # on the module and on the provider. The helpers that need no provider
      # are class methods of the module, which the provider's own methods of
      # the same name call; those that read the configuration are methods of
      # the provider.
      module Models
        JP_REGIONS = %w[ap-northeast-1 ap-northeast-3]
        AU_REGIONS = %w[ap-southeast-2 ap-southeast-4]

        MANTLE_ENDPOINT = "mantle"

        def models_api_base : String
          @config.bedrock_api_base || "https://bedrock.#{bedrock_region}.amazonaws.com"
        end

        def models_url : String
          "/foundation-models"
        end

        def mantle_models_url : String
          "v1/models"
        end

        def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                  provider_model : Model? = nil) : Model?
          normalized_id = model_id.sub(region_prefix_pattern, "")
          context_override = nil
          normalized_id = normalized_id.gsub(/:(\d+)k\b/) do |_, match|
            context_override = match[1].to_i64 * 1000
            ""
          end
          source = models_dev_by_key["bedrock:#{normalized_id}"]?
          return unless source

          data = source.to_h.merge({"id" => JSON::Any.new(model_id)})
          data["context_window"] = JSON::Any.new(context_override) if context_override
          Model.new(data)
        end

        # The mantle catalog reports ids and nothing else, so entries carry
        # only what the endpoint states. models.dev fills in limits and
        # pricing for the ids it knows during a registry refresh.
        def self.parse_mantle_models_response(response : Transport::Response, slug : String) : Array(Model)
          Models.json_list(Support::JSONValue.dig?(response.body, "data")).compact_map do |model_data|
            id = Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "id"))
            next unless id

            Model.build(
              id: id,
              name: id,
              provider: slug,
              created_at: mantle_created_at(Support::JSONValue.dig?(model_data, "created")),
              modalities: Model::Modalities.new(input: ["text"], output: ["text"]),
              capabilities: ["streaming"],
              metadata: {"endpoint" => JSON::Any.new(MANTLE_ENDPOINT)}
            )
          end
        end

        # Models both catalogs list keep their Converse metadata and gain the
        # mantle tag, because mantle is where CrystalLLM sends them.
        def self.merge_mantle_models(converse_models : Array(Model), mantle_models : Array(Model)) : Array(Model)
          by_id = converse_models.to_h { |model| {model.id, model} }

          tagged = mantle_models.map do |model|
            listed = by_id.delete(model.id)
            listed ? tag_mantle_endpoint(listed) : model
          end

          by_id.values + tagged
        end

        def self.tag_mantle_endpoint(model : Model) : Model
          data = model.to_h
          metadata = data["metadata"]?.try(&.as_h?) || {} of String => JSON::Any
          Model.new(data.merge({"metadata" => JSON::Any.new(metadata.merge({"endpoint" => JSON::Any.new(MANTLE_ENDPOINT)}))}))
        end

        def self.mantle_created_at(created : JSON::Any?) : Time?
          case raw = created.try(&.raw)
          when Int64   then Time.unix(raw)
          when Float64 then Time.unix_ms((raw * 1000).to_i64)
          end
        end

        def parse_list_models_response(response : Transport::Response, slug : String,
                                       profile_ids : Array(String) = [] of String) : Array(Model)
          Models.json_list(Support::JSONValue.dig?(response.body, "modelSummaries")).compact_map do |model_data|
            model_data.as_h?.try { |data| create_model_info(data, slug, profile_ids: profile_ids) }
          end
        end

        # The region's actual cross-region inference profile ids. Some
        # geography prefixes cannot be synthesized from the region alone:
        # Tokyo serves both apac. and jp. profiles.
        def inference_profile_ids : Array(String)
          ids = [] of String?
          token = nil

          loop do
            url = "/inference-profiles?maxResults=1000&typeEquals=SYSTEM_DEFINED"
            url += "&nextToken=#{URI.encode_www_form(token)}" if token
            body = signed_get(models_api_base, url).body
            ids.concat(Models.json_list(Support::JSONValue.dig?(body, "inferenceProfileSummaries")).map do |summary|
              Support::JSONValue.string?(Support::JSONValue.dig?(summary, "inferenceProfileId"))
            end)
            token = Support::JSONValue.string?(Support::JSONValue.dig?(body, "nextToken"))
            break unless token
          end

          ids.compact
        rescue error
          CrystalLLM.logger.debug { "Error fetching Bedrock inference profiles: #{error.message}" }
          [] of String
        end

        def create_model_info(model_data : Hash(String, JSON::Any), slug : String, capabilities = nil, *,
                              profile_ids : Array(String) = [] of String) : Model
          model_id = model_id_with_region(Support::JSONValue.string?(model_data["modelId"]?).to_s, model_data,
            profile_ids)
          converse_data = model_data["converse"]?.try(&.as_h?) || {} of String => JSON::Any
          family = Support::JSONValue.string?(model_data["modelFamily"]?) ||
                   Support::JSONValue.string?(model_data["providerName"]?).try(&.downcase)

          Model.build(
            id: model_id,
            name: Support::JSONValue.string?(model_data["modelName"]?),
            provider: slug,
            family: family,
            created_at: nil,
            context_window: Models.parse_context_window(model_data),
            max_output_tokens: Support::JSONValue.integer?(converse_data["maxTokensMaximum"]?) ||
                               Support::JSONValue.integer?(converse_data["maxTokensDefault"]?),
            modalities: Model::Modalities.new(
              input: Models.normalize_modalities(model_data["inputModalities"]?),
              output: Models.normalize_modalities(model_data["outputModalities"]?)
            ),
            capabilities: Models.parse_capabilities(model_data),
            pricing: {} of String => JSON::Any,
            metadata: {
              "provider_name"   => model_data["providerName"]? || JSON::Any.new(nil),
              "model_arn"       => model_data["modelArn"]? || JSON::Any.new(nil),
              "inference_types" => model_data["inferenceTypesSupported"]? || JSON::Any.new(nil),
              "converse"        => JSON::Any.new(converse_data),
            }
          )
        end

        def model_id_with_region(model_id : String, model_data : Hash(String, JSON::Any),
                                 profile_ids : Array(String) = [] of String) : String
          inference_types = Support::JSONValue.strings(model_data["inferenceTypesSupported"]?)
          return model_id unless Models.inference_profile_only?(inference_types)

          listed_profile_id(model_id, profile_ids) || with_region_prefix(model_id, @config.bedrock_region)
        end

        def listed_profile_id(model_id : String, profile_ids : Array(String)) : String?
          candidates = profile_ids.select(&.ends_with?(".#{model_id}"))
          preferred = Models.region_prefix_candidates(@config.bedrock_region).compact_map do |prefix|
            candidates.find { |profile_id| profile_id == "#{prefix}.#{model_id}" }
          end.first?

          preferred || candidates.first?
        end

        # Which endpoint serves a model is a fact about the catalogs, not
        # about the id: mantle spells some Converse models differently and
        # lists models Converse has never heard of. The registry records it,
        # so ask the registry first and read the id only for models it does
        # not list.
        #
        # Claude is the exception. Converse only ever serves it under a dated
        # and versioned id, so a bare anthropic. id means mantle even on
        # accounts whose catalog listing hides Claude behind the AWS Sales
        # agreement.
        def self.mantle_model?(model_id : String, models : CrystalLLM::Models) : Bool
          return mantle_model_id?(model_id) if model_id.starts_with?("anthropic.")

          listed = registered_model(model_id, models)
          return Support::JSONValue.string?(listed.metadata["endpoint"]?) == MANTLE_ENDPOINT if listed

          mantle_model_id?(model_id)
        end

        def self.registered_model(model_id : String, models : CrystalLLM::Models) : Model?
          models.all_including_unlisted.find { |model| model.provider == "bedrock" && model.id == model_id }
        end

        # The bedrock-mantle endpoint serves bare vendor.model ids under
        # exactly that id. Converse ids carry a date or :N version suffix, a
        # cross-region inference prefix, or both.
        def self.mantle_model_id?(model_id : String) : Bool
          return false if model_id.includes?(':') || model_id.matches?(/\d{8}/)
          return false if region_prefixed?(model_id)

          model_id.includes?('.')
        end

        def self.resolve_registry_id(model_id : String, models : CrystalLLM::Models, config : Configuration) : String
          region = config.bedrock_region.to_s
          return model_id if region.empty?
          return model_id if region_prefixed?(model_id)
          return model_id if mantle_model_id?(model_id)

          candidate = registered_profile_candidate(model_id, models, region)
          return model_id unless candidate

          inference_types = Support::JSONValue.strings(candidate.metadata["inference_types"]?)
          inference_profile_only?(inference_types) ? candidate.id : model_id
        end

        def self.registered_profile_candidate(model_id : String, models : CrystalLLM::Models, region : String) : Model?
          region_prefix_candidates(region).each do |prefix|
            prefixed = prefixed_with(model_id, prefix)
            candidate = models.all_including_unlisted.find { |model| model.provider == "bedrock" && model.id == prefixed }
            return candidate if candidate
          end

          nil
        end

        def self.inference_profile_only?(inference_types : Array(String)) : Bool
          inference_types.includes?("INFERENCE_PROFILE") && !inference_types.includes?("ON_DEMAND")
        end

        def self.with_region_prefix(model_id : String, region : String?) : String
          prefixed_with(model_id, region_prefix(region))
        end

        def with_region_prefix(model_id : String, region : String?) : String
          Models.with_region_prefix(model_id, region)
        end

        def self.prefixed_with(model_id : String, prefix : String) : String
          if region_prefixed?(model_id)
            model_id.sub(region_prefix_pattern, "#{prefix}.")
          else
            "#{prefix}.#{model_id}"
          end
        end

        # Inference profile ids use geography prefixes, not region name
        # segments: ap-* regions are apac., GovCloud is us-gov.
        def self.region_prefix(region : String?) : String
          region = region.to_s
          return "us" if region.empty?
          return "us-gov" if region.starts_with?("us-gov")

          geography = region.split('-').first
          geography == "ap" ? "apac" : geography
        end

        def region_prefix(region : String?) : String
          Models.region_prefix(region)
        end

        # Countries with their own residency-preserving profiles come before
        # the broad geography, so Tokyo prefers jp. over apac. Some models
        # ship with only a global. profile, so that is the last resort.
        def self.region_prefix_candidates(region : String?) : Array(String)
          region = region.to_s
          specific = ("jp" if JP_REGIONS.includes?(region)) || ("au" if AU_REGIONS.includes?(region))
          [specific, region_prefix(region), "global"].compact
        end

        def region_prefix_candidates(region : String?) : Array(String)
          Models.region_prefix_candidates(region)
        end

        def self.region_prefixed?(model_id : String) : Bool
          model_id.matches?(region_prefix_pattern)
        end

        def self.region_prefix_pattern : Regex
          /\A(?:#{Protocols::Converse::REGION_PREFIXES.join('|')})\./
        end

        def self.normalize_modalities(modalities : JSON::Any | Array(String) | Nil) : Array(String)
          list = modalities.is_a?(Array(String)) ? modalities : json_list(modalities).map { |item| item.as_s? || item.to_s }
          list.map do |modality|
            normalized = modality.downcase
            case normalized
            when "embedding" then "embeddings"
            when "speech"    then "audio"
            else                  normalized
            end
          end
        end

        def normalize_modalities(modalities : JSON::Any | Array(String) | Nil) : Array(String)
          Models.normalize_modalities(modalities)
        end

        # A summary's converse block is metadata Bedrock fills in for some
        # models, not a statement that Converse serves them: Nova Lite,
        # Llama 3.3 and Mistral Large take tool calls without one. Whether
        # Converse accepts the model at all is the closest thing the listing
        # has to a tool-use flag.
        def self.parse_capabilities(model_data : Hash(String, JSON::Any)) : Array(String)
          capabilities = [] of String
          capabilities << "streaming" if Support::JSONValue.truthy?(model_data["responseStreamingSupported"]?)

          converse = model_data["converse"]?.try(&.as_h?) || {} of String => JSON::Any
          sync = Support::JSONValue.dig?(model_data, "inferenceAPIsSupported", "converse", "sync")
          capabilities << "function_calling" if Support::JSONValue.truthy?(sync)
          embedded = Support::JSONValue.dig?(converse, "reasoningSupported", "embedded")
          capabilities << "reasoning" if Support::JSONValue.truthy?(embedded)

          capabilities
        end

        def parse_capabilities(model_data : Hash(String, JSON::Any)) : Array(String)
          Models.parse_capabilities(model_data)
        end

        def self.parse_context_window(model_data : Hash(String, JSON::Any)) : Int64?
          value = Support::JSONValue.dig?(model_data, "description", "maxContextWindow").try(&.as_s?)
          return unless value

          if value.matches?(/\A\d+[kK]\z/)
            value.rchop.to_i64 * 1000
          elsif value.matches?(/\A\d+\z/)
            value.to_i64
          end
        end

        def parse_context_window(model_data : Hash(String, JSON::Any)) : Int64?
          Models.parse_context_window(model_data)
        end

        # Ruby's `Array(value)` for a JSON value.
        def self.json_list(value : JSON::Any?) : Array(JSON::Any)
          list = [] of JSON::Any
          return list if value.nil? || value.raw.nil?

          value.as_a? || list.push(value)
        end
      end
    end
  end
end
