# ported from lib/ruby_llm/models/lookup.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Models
    # Finds registry entries by model id, resolving aliases, provider registry
    # ids, and deployments, and preferring first-party providers.
    #
    # :nodoc:
    module Lookup
      private def models_by_id : Hash(String, Array(Model))
        models = @models
        index = @model_index
        unless index && index[0].same?(models)
          index = @model_index = {models, models.group_by(&.id)}
        end
        index[1]
      end

      private def find_with_provider(model_id : String, provider : String, config : Configuration? = nil) : Model
        deployed_id = Provider.resolve(provider).try(&.deployed_model_id(model_id, config || CrystalLLM.config))
        return find_registered(model_id, provider, config) unless deployed_id

        model = find_deployed_model(model_id, deployed_id, provider, config)
        data = model.to_h
        data["id"] = JSON::Any.new(model_id)
        data["metadata"] = JSON::Any.new(model.metadata.merge({"deployed_model_id" => JSON::Any.new(model.id)}))
        Model.new(data)
      end

      private def find_deployed_model(deployment : String, model_id : String, provider : String,
                                      config : Configuration?) : Model
        find_registered(model_id, provider, config)
      rescue ModelNotFoundError
        raise ConfigurationError.new(
          "Deployment #{deployment.inspect} points to unknown model #{model_id.inspect} " \
          "for provider: #{provider.inspect}. #{refresh_registry_guidance}"
        )
      end

      private def find_registered(model_id : String, provider : String, config : Configuration?) : Model
        resolved_id = Aliases.resolve(model_id, provider)
        resolved_id = resolve_provider_registry_id(resolved_id, provider, config)
        index = models_by_id
        index[resolved_id]?.try(&.find { |model| model.provider == provider }) ||
          index[model_id]?.try(&.find { |model| model.provider == provider }) ||
          raise_model_not_found(model_id, provider: provider)
      end

      private def resolve_provider_registry_id(model_id : String, provider : String,
                                               config : Configuration? = nil) : String
        provider_class = Provider.resolve(provider)
        return model_id unless provider_class

        provider_class.resolve_registry_id(model_id, self, config || CrystalLLM.config)
      end

      # A name can be one provider's exact id and another's alias:
      # claude-opus-4 is exact on vertexai, an alias on anthropic. Provider
      # preference settles it, not the kind of match.
      private def find_without_provider(model_id : String) : Model
        preferred_match(bare_matches(model_id)) || raise_model_not_found(model_id)
      end

      private def bare_matches(model_id : String) : Array(Model)
        resolved_id = Aliases.resolve(model_id)
        matches = models_by_id[model_id]? || [] of Model
        resolved_id == model_id ? matches : matches + aliased_matches(model_id, resolved_id)
      end

      # One provider's configuration problem, such as a stale deployment, must
      # not hide another provider that serves the name, so it is raised only
      # when nothing else resolves it.
      private def find_on_configured_providers(model_id : String, config : Configuration) : Model
        errors = [] of ConfigurationError
        begin
          preferred_match(configured_candidates(model_id, config, errors)) || find_without_provider(model_id)
        rescue e : ModelNotFoundError
          raise errors.first? || e
        end
      end

      # Bare-name matches come first so they win ties; each configured
      # provider then adds what it serves under its own alias or registry id,
      # as with `provider:`.
      private def configured_candidates(model_id : String, config : Configuration,
                                        errors : Array(ConfigurationError)) : Array(Model)
        slugs = Provider.configured_providers(config).map(&.slug)
        matches = bare_matches(model_id).select { |model| slugs.includes?(model.provider) }
        matches + slugs.compact_map do |slug|
          begin
            find_with_provider(model_id, slug, config)
          rescue ModelNotFoundError
            nil
          rescue e : ConfigurationError
            errors << e
            nil
          end
        end
      end

      private def aliased_matches(model_id : String, resolved_id : String) : Array(Model)
        (models_by_id[resolved_id]? || [] of Model).select do |model|
          Aliases.resolve(model_id, model.provider) == resolved_id
        end
      end

      private def raise_model_not_found(model_id : String, *, provider : String? = nil) : NoReturn
        message = "Unknown model: #{model_id.inspect}"
        message = "#{message} for provider: #{provider.inspect}" if provider

        raise ModelNotFoundError.new("#{message}. #{refresh_registry_guidance}")
      end

      private def refresh_registry_guidance : String
        "If the model exists at the provider, refresh the registry with `CrystalLLM.models.refresh`."
      end

      private def preferred_match(candidates : Array(Model)) : Model?
        return candidates.first? if candidates.size <= 1

        candidates.min_by do |model|
          index = PROVIDER_PREFERENCE.index(model.provider)
          {model.unlisted? ? 1 : 0, index || PROVIDER_PREFERENCE.size}
        end
      end
    end
  end
end
