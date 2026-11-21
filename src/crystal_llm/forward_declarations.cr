# TODO(2.0 port): TEMPORARY FILE. Delete it when `provider.rb` is ported;
# `spec_legacy/` empty means this file is gone.
#
# The data and value layers (Model, Models, Cost, Accounting::Usage, Message,
# Thinking) call into Provider, which is ported in a later stage. This file
# declares the part of it they call, so the layers compile and can be
# specified. Everything here is reopenable and is meant to be MOVED into the
# real file, not kept beside it.
require "json"

module CrystalLLM
  # TODO(2.0 port): needs Provider — a partial port of the CLASS-LEVEL registry
  # of lib/ruby_llm/provider.rb @ 2.2.3, limited to what Model, Models, Cost,
  # Accounting::Usage, Message, and Thinking call. When provider.rb is ported,
  # move these definitions there and finish them:
  #
  # - `Provider#initialize` must also run `ensure_configured!` and build the
  #   `Transport::Connection`.
  # - `Provider#list_models` must delegate to `listing_protocol.list_models`.
  # - `Provider.register` must also declare the provider's configuration
  #   options plus a `<slug>_protocol` option (in this shard: the provider file
  #   reopens `Configuration` and declares them with `option`).
  # - `Provider.answer_text` and `Provider.web_sources` must ask the
  #   provider's protocols (see the notes on them below).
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

    # The instance methods below are what `Transport::Connection` and
    # `Transport::ErrorMiddleware` call on a provider. They are ported from
    # provider.rb @ 2.2.3 as they stand there; move them with the rest.

    # Returns the base URL that relative endpoint paths resolve against.
    # The base implementation raises NotImplementedError, so every subclass
    # must define it.
    #
    #     def api_base : String
    #       @config.acme_api_base || "https://api.acme.ai/v1"
    #     end
    def api_base : String
      raise NotImplementedError.new("#{self.class}#api_base")
    end

    # Returns the headers merged into every request. The default is an
    # empty hash. Override to supply authentication.
    #
    #     def headers : Hash(String, String)
    #       {"Authorization" => "Bearer #{@config.acme_api_key}"}
    #     end
    def headers : Hash(String, String)
      {} of String => String
    end

    # Returns how many seconds the service asked us to wait before retrying
    # a rate-limited request, or nil when the response carries no timing
    # information. The retry middleware already honors the standard
    # `Retry-After` header; override this to read provider-specific
    # rate-limit headers or the error body.
    #
    #     def retry_delay(response : Transport::Response) : Float64?
    #       response.response_headers.try(&.["x-acme-ratelimit-reset"]?).try(&.to_f64?)
    #     end
    def retry_delay(response : Transport::Response) : Float64?
      nil
    end

    # What the provider wrote about the error in *response*, or nil.
    #
    # Divergence: ruby_llm returns whatever the body holds. Here the base
    # implementation returns a String; an override may return a `JSON::Any`,
    # which the transport renders as JSON text.
    #
    # :nodoc:
    def parse_error(response : Transport::Response) : String?
      body = parse_error_body(response)
      return unless body

      if part = body.as_h?
        error_part_message(JSON::Any.new(part))
      elsif parts = body.as_a?
        messages = parts.compact_map { |item| error_part_message(item) }.reject(&.empty?)
        messages.empty? ? nil : messages.join(". ")
      else
        Support::JSONValue.string?(body)
      end
    end

    # Returns the status a response sent as a success really means, for a
    # provider that reports failures in a 2xx body, or nil.
    #
    # :nodoc:
    def error_status(response : Transport::Response) : Int32?
      nil
    end

    # Returns the provider's code for an error *response*, such as
    # "invalid_request_error", from the body's `code`, `status`, or `type`
    # under `error`, or its `code` or `type`, or nil. Override when the
    # provider names its errors elsewhere.
    #
    # :nodoc:
    def parse_error_code(response : Transport::Response) : String?
      body = parse_error_body(response)
      body = body.as_a.find(&.as_h?) if body && body.as_a?
      fields = body.try(&.as_h?)
      return unless fields

      candidates = [] of JSON::Any?
      if error = fields["error"]?.try(&.as_h?)
        candidates << error["code"]? << error["status"]? << error["type"]?
      end
      candidates << fields["code"]?
      candidates << fields["type"]? unless fields["type"]?.try(&.as_s?) == "error"
      candidates.compact_map { |candidate| candidate.try(&.as_s?) }.find(&.matches?(Error::ERROR_CODE))
    end

    private def try_parse_json(maybe_json : JSON::Any) : JSON::Any
      text = maybe_json.as_s?
      return maybe_json unless text

      JSON.parse(text)
    rescue JSON::ParseException
      maybe_json
    end

    private def parse_error_body(response : Transport::Response) : JSON::Any?
      body = response.body
      raw = body.raw
      return if raw.nil?
      return if (raw.is_a?(String) || raw.is_a?(Array) || raw.is_a?(Hash)) && raw.empty?

      try_parse_json(body)
    end

    private def error_part_message(part : JSON::Any) : String?
      fields = part.as_h?
      return Support::JSONValue.string?(part) unless fields

      error = fields["error"]?
      if text = error.try(&.as_s?)
        return text
      end

      detail = fields["detail"]?
      messages = [error, part, detail].compact_map do |source|
        source.try(&.as_h?).try(&.["message"]?)
      end
      (messages + [detail]).compact_map { |message| message.try(&.as_s?) }.first? ||
        validation_detail_message(detail)
    end

    private def validation_detail_message(detail : JSON::Any?) : String?
      errors = detail.try(&.as_a?)
      return unless errors

      messages = errors.compact_map { |error| format_validation_error(error) }
      messages.empty? ? nil : messages.join("; ")
    end

    private def format_validation_error(error : JSON::Any) : String?
      fields = error.as_h?
      return unless fields

      location = Support::JSONValue.strings(fields["loc"]?).join(".")
      text = [location, Support::JSONValue.string?(fields["msg"]?)].compact.reject(&.empty?).join(": ")
      text.empty? ? nil : text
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

    # Returns the thinking options that turn thinking off for *model_id*, or
    # nil when the provider has no off control beyond the model registry.
    #
    # :nodoc:
    def self.thinking_off_control(model_id : String) : Hash(String, JSON::Any)?
      nil
    end

    # Returns the part of *message* that holds its answer, or nil when no
    # protocol of the provider marks parts of a turn as intermediate.
    #
    # TODO(2.0 port): needs Protocol — ruby_llm returns the first non-nil
    # `protocol.parse_answer_text(message)` among the provider's protocols
    # that define it.
    #
    # :nodoc:
    def self.answer_text(message : Message) : String?
      nil
    end

    # Returns the pages hosted web searches used for *message*.
    #
    # TODO(2.0 port): needs Protocol — ruby_llm concatenates
    # `protocol.parse_web_sources(message)` over the provider's protocols
    # that define it.
    #
    # :nodoc:
    def self.web_sources(message : Message) : Array(WebSource)
      [] of WebSource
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
