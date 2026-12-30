# ported from lib/ruby_llm/cached_content.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A CachedContent is a provider-side prompt cache resource. Create one
  # with `.create` from a long, stable prompt prefix, then attach it to a
  # chat so later requests read the cached tokens instead of resending
  # them. This lifecycle requires a provider with managed cache resources;
  # automatic prompt caching is configured with `Chat#with_caching`.
  #
  #     cache = CrystalLLM.cache(big_document, model: "gemini-3.7-flash", ttl: 3600)
  #     chat = CrystalLLM.chat(model: "gemini-3.7-flash").with_caching(id: cache)
  #     chat.ask "What does the document conclude?"
  #     cache.delete
  #
  # Cache names are provider-owned. Persist `#provider` alongside `#name`
  # and pass it back when finding the cache later.
  class CachedContent
    include Support::Inspectable

    # :nodoc:
    def inspect_attributes
      {name: name, model: model, provider: provider, expires_at: expires_at}
    end

    # The provider-assigned resource name, such as
    # `"cachedContents/abc123"`.
    getter name : String

    # The model the cache was created for.
    getter model : String?

    # The slug of the provider that stores the cache.
    getter provider : String?

    # The Time the provider stored the cache.
    getter created_at : Time?

    # The Time the provider will delete the cache.
    getter expires_at : Time?

    # The number of tokens stored in the cache.
    getter tokens : Int64?

    # The raw provider response data for the cache, as a Hash.
    getter metadata : Hash(String, JSON::Any)

    @provider_instance : Provider?

    # :nodoc:
    def initialize(*, @name : String, @model : String? = nil, provider_instance : Provider? = nil,
                   provider : String | Symbol | Nil = nil, @created_at : Time? = nil, @expires_at : Time? = nil,
                   tokens : Int? = nil, metadata = nil)
      @provider_instance = provider_instance
      @provider = provider.try(&.to_s) || provider_instance.try(&.slug)
      @tokens = tokens.try(&.to_i64)
      @metadata = Accounting::Fields.hash(metadata)
    end

    # Deletes the cache resource from the provider. Returns self.
    def delete : self
      provider_instance.delete_cache(name)
      self
    end

    # Extends the cache's lifetime to *ttl* from now, given as seconds, a
    # `Time::Span`, or a provider duration string such as `"600s"`.
    # Updates `#expires_at` and returns self.
    #
    #     cache.renew(ttl: 1.hour)
    def renew(*, ttl : String | Int | Time::Span) : self
      refreshed = provider_instance.extend_cache(name, ttl: ttl.is_a?(Int) ? ttl.to_i64 : ttl)
      @expires_at = refreshed.expires_at
      @metadata = refreshed.metadata
      self
    end

    # Creates a provider-side prompt cache from *content* and returns a
    # CachedContent. Also available as `CrystalLLM.cache`.
    #
    #     CrystalLLM::CachedContent.create(big_document, model: "gemini-3.7-flash")
    #
    # *content* is the text to cache; pass file attachments with *with*
    # the way `Chat#ask` accepts them. *instructions* caches a system
    # prompt alongside the content, and *ttl* sets the cache lifetime in
    # seconds, as a `Time::Span`, or as a provider duration string such as
    # `"300s"`. When *provider* is omitted, the model's default provider is
    # used. The content must exceed the model's minimum cacheable token
    # count.
    def self.create(content : String?, *, model : String, ttl : String | Int | Time::Span | Nil = nil,
                    instructions : String? = nil, provider : String | Symbol | Nil = nil,
                    context : Context? = nil, with sources = nil) : CachedContent
      config = context.try(&.config) || CrystalLLM.config
      model_instance, provider_instance = Models.resolve(model, provider: provider, config: config)

      provider_instance.cache_content(content, model: model_instance, ttl: ttl.is_a?(Int) ? ttl.to_i64 : ttl,
        instructions: instructions, with: sources)
    end

    # Fetches an existing cache resource by *name* and returns a
    # CachedContent. When *provider* is omitted, the provider of the
    # configured default model is used.
    #
    #     cache = CrystalLLM::CachedContent.find("cachedContents/abc123", provider: :gemini)
    def self.find(name : String, *, provider : String | Symbol | Nil = nil,
                  context : Context? = nil) : CachedContent
      config = context.try(&.config) || CrystalLLM.config

      provider_instance = if provider
                            Provider.resolve!(provider).new(config)
                          else
                            Models.resolve(config.default_model, config: config).last
                          end
      provider_instance.find_cache(name)
    end

    # ruby_llm calls the provider it was built with, and fails with a
    # NoMethodError when it was built without one.
    private def provider_instance : Provider
      @provider_instance || raise Error.new("This cached content was built without a provider")
    end
  end
end
