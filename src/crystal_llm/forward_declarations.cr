# TODO(2.0 port): TEMPORARY FILE. Delete it when `provider.rb`, `message.rb`,
# and `progress.rb` are ported; `spec_legacy/` empty means this file is gone.
#
# The data layer (Model, Models, Cost, Accounting::Usage) calls into types
# that are ported in later stages. This file declares the part of them it
# calls, so the layer compiles and can be specified. Everything here is
# reopenable and is meant to be MOVED into the real file, not kept beside it.
require "json"

module CrystalLLM
  # TODO(2.0 port): needs Message — `Accounting::Usage::Entry#message` and
  # `Usage::Result` refer to it. Declared empty; `message.cr` defines it.
  class Message
  end

  # TODO(2.0 port): needs Progress — `Support::ProgressReporter` hands one to
  # its listener. Declared empty; `progress.cr` defines it.
  class Progress
  end

  # TODO(2.0 port): needs Provider — a partial port of the CLASS-LEVEL registry
  # of lib/ruby_llm/provider.rb @ 2.2.3, limited to what Model, Models, Cost,
  # and Accounting::Usage call. When provider.rb is ported, move these
  # definitions there and finish them:
  #
  # - `Provider#initialize` must also run `ensure_configured!` and build the
  #   `Transport::Connection`.
  # - `Provider#list_models` must delegate to `listing_protocol.list_models`.
  # - `Provider.register` must also declare the provider's configuration
  #   options plus a `<slug>_protocol` option (in this shard: the provider file
  #   reopens `Configuration` and declares them with `option`).
  # - `configuration_options`, `protocol`/`protocols`, and the rest of the
  #   class and instance surface are not declared here at all.
  class Provider
    # A provider's narrow model-capability augmenter. ruby_llm duck-types it
    # (a module answering `augment(capabilities, model_id:, modalities:)`); a
    # Crystal augmenter is a module that `extend`s this one.
    module CapabilityAugmenter
      abstract def augment(capabilities : Array(String), *, model_id : String?,
                           modalities : Hash(String, JSON::Any)) : Array(String)
    end

    @@providers = {} of String => Provider.class
    @@slugs = {} of Provider.class => String
    @@model_registry_files = {} of String => String

    # The Configuration the provider was built with.
    getter config : Configuration

    def initialize(@config : Configuration)
    end

    # Returns the provider slug, delegating to `Provider.slug`.
    def slug : String
      self.class.slug
    end

    # Returns the human-readable provider name.
    def name : String
      self.class.display_name
    end

    def list_models : Array(Model)
      raise NotImplementedError.new("#{self.class}#list_models")
    end

    # Returns the provider slug, a short lowercase string that identifies the
    # provider. Set by `register`, or derived from the class name.
    def self.slug : String
      @@slugs[self]? || name.split("::").last.downcase
    end

    def self.slug=(slug : String)
      @@slugs[self] = slug
    end

    # Returns the human-readable provider name, derived from the class name.
    def self.display_name : String
      name.split("::").last
    end

    # Returns the provider's capability augmenter, or nil when models.dev and
    # the provider listing are sufficient.
    def self.capabilities : CapabilityAugmenter?
      nil
    end

    # The factor a cache write with lifetime *ttl* costs over the input price,
    # or nil when the provider prices every lifetime alike.
    def self.cache_write_input_multiplier(model_id : String, ttl : String) : Float64?
      nil
    end

    def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                              provider_model : Model? = nil) : Model?
      nil
    end

    # The id registered for a models.dev entry.
    def self.models_dev_model_id(id : String) : String
      id
    end

    # The models.dev provider ids whose catalogs list this provider's models.
    def self.models_dev_provider_ids : Array(String)
      [] of String
    end

    # Returns the configuration keys that must be set before the provider is
    # usable.
    def self.configuration_requirements : Array(String)
      [] of String
    end

    # Returns whether the provider talks to a locally hosted service.
    def self.local? : Bool
      false
    end

    def self.remote? : Bool
      !local?
    end

    # Returns whether the provider accepts model ids missing from the model
    # registry.
    def self.assume_models_exist? : Bool
      false
    end

    # Returns whether *operation* requires an inference model.
    def self.model_required?(*, operation : String) : Bool
      true
    end

    def self.configured?(config : Configuration) : Bool
      configuration_requirements.all? { |requirement| config.configured?(requirement) }
    end

    # Registers *provider_class* under the slug *name*. A provider may pass
    # the path to its own model catalog as *models*.
    def self.register(name : String | Symbol, provider_class : Provider.class, *, models : String? = nil) : Nil
      slug = name.to_s
      provider_class.slug = slug
      @@providers[slug] = provider_class
      if models
        @@model_registry_files[slug] = models
      else
        @@model_registry_files.delete(slug)
      end
    end

    def self.resolve(name : String | Symbol) : Provider.class | Nil
      @@providers[name.to_s]?
    end

    def self.resolve!(name : String | Symbol) : Provider.class
      @@providers[name.to_s]? ||
        raise Error.new("Unknown provider: #{name.inspect}. Available providers: #{@@providers.keys.join(", ")}")
    end

    # Resolves *model_id* to the id the registry stores it under for this
    # provider.
    def self.resolve_registry_id(model_id : String, models : Models, config : Configuration? = nil) : String
      model_id
    end

    # Returns the id of the model that the deployment named *model_id* runs,
    # or nil when the provider has no deployments.
    def self.deployed_model_id(model_id : String, config : Configuration? = nil) : String?
      nil
    end

    # Returns the global registry of providers, mapping slugs to classes.
    def self.providers : Hash(String, Provider.class)
      @@providers
    end

    def self.model_registry_files : Hash(String, String)
      @@model_registry_files
    end

    def self.configured_providers(config : Configuration) : Array(Provider.class)
      @@providers.values.select(&.configured?(config))
    end

    def self.configured_remote_providers(config : Configuration) : Array(Provider.class)
      @@providers.values.select { |provider| provider.remote? && provider.configured?(config) }
    end
  end
end
