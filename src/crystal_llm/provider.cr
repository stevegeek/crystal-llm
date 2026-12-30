# ported from lib/ruby_llm/provider.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"
require "./error"

module CrystalLLM
  # A Provider connects CrystalLLM to one AI service. It knows where to talk
  # (host, authentication headers, configuration) and which protocol to
  # speak for a given model and request. The wire formats themselves live
  # under `CrystalLLM::Protocols`.
  #
  # Subclass Provider to support a new service, then make it available
  # with `Provider.register`:
  #
  #     class CrystalLLM::Configuration
  #       nilable_string_option acme_api_key
  #       nilable_string_option acme_protocol
  #     end
  #
  #     class Acme < CrystalLLM::Provider
  #       protocol :chat_completions, CrystalLLM::Protocols::ChatCompletions
  #
  #       def self.configuration_options : Array(String)
  #         %w[acme_api_key]
  #       end
  #
  #       def api_base : String
  #         "https://api.acme.ai/v1"
  #       end
  #
  #       def headers : Hash(String, String)
  #         {"Authorization" => "Bearer #{@config.acme_api_key}"}
  #       end
  #     end
  #
  #     CrystalLLM::Provider.register :acme, Acme
  #
  # Divergences from ruby_llm:
  # - `protocol` is a macro. With `batches:` it defines, inside the provider,
  #   the subclass that ruby_llm builds at runtime with
  #   `Class.new(protocol_class) { include batches }`.
  # - `register` cannot define configuration options at runtime: the
  #   provider's file reopens `Configuration` and declares each of its
  #   options, and `<slug>_protocol`, with `option` or
  #   `nilable_string_option`.
  # - What a request is, for `protocol_for` and `resolve_protocol`, is a
  #   `Provider::Request` value where ruby_llm passes keywords.
  # - Operations, option names, and protocol names are Strings; a Symbol is
  #   accepted where one names a protocol or a provider.
  # - A batch is described by a `Hash(String, JSON::Any)`, so the protocol
  #   that made it is recorded under "batch_protocol" by its registered
  #   name, where ruby_llm stores the class.
  # - The streaming operations take a block, as in ruby_llm, or an
  #   `on_chunk:` Proc.
  class Provider
    include Support::Inspectable

    # A provider's narrow model-capability augmenter. ruby_llm duck-types it
    # (a module answering `augment(capabilities, model_id:, modalities:)`); a
    # Crystal augmenter is a module that `extend`s this one.
    module CapabilityAugmenter
      abstract def augment(capabilities : Array(String), *, model_id : String?,
                           modalities : Hash(String, JSON::Any)) : Array(String)
    end

    # What a request needs of a protocol: the operation, and for a chat
    # request the parts that can decide which protocol serves it. ruby_llm
    # passes these to `protocol_for` and `resolve_protocol` as keywords.
    #
    #     def protocol_for(model : Model?, request : Request) : Protocol.class
    #       return fetch_protocol("rerank") if request.operation == "rerank"
    #
    #       super
    #     end
    struct Request
      # The operation other than chat ("embed", "paint", "transcribe",
      # "speak", "moderate", "ocr", "rerank", "judge", "animate", "cache",
      # "tokenize", "compose"), or nil for a chat request.
      getter operation : String?
      getter tools : Hash(String, Tool)
      getter schema : Hash(String, JSON::Any)?
      getter thinking : Thinking::Config?
      getter tool_prefs : Hash(String, JSON::Any)?
      getter? citations : Bool
      getter provider_tools : Array(Tools::ProviderTools::Entry)
      getter messages : Array(Message)

      def initialize(*, operation : String | Symbol | Nil = nil, @tools : Hash(String, Tool) = {} of String => Tool,
                     @schema : Hash(String, JSON::Any)? = nil, @thinking : Thinking::Config? = nil,
                     @tool_prefs : Hash(String, JSON::Any)? = nil, @citations : Bool = false,
                     @provider_tools : Array(Tools::ProviderTools::Entry) = [] of Tools::ProviderTools::Entry,
                     @messages : Array(Message) = [] of Message)
        @operation = operation.try(&.to_s)
      end
    end

    private BATCH_RATE_COMPONENTS = [
      Cost::Component::Input,
      Cost::Component::Output,
      Cost::Component::CacheRead,
      Cost::Component::CacheWrite,
      Cost::Component::Thinking,
    ]

    @@providers = {} of String => Provider.class
    @@slugs = {} of Provider.class => String
    @@model_registry_files = {} of String => String
    @@protocols = {} of Provider.class => Hash(String, Protocol.class)
    @@default_protocols = {} of Provider.class => String

    # The Configuration the provider was built with.
    getter config : Configuration

    @connection : Transport::Connection? = nil

    # Answers requests in place of the provider, for
    # `crystal_llm/test_helper`, which installs one with
    # `Provider.interceptor=`. While it is `#active?`, `Provider#initialize`
    # skips the configuration check. Each operation returns what the
    # interceptor's method of that name returns, or asks the provider when it
    # returns nil (ruby_llm prepends a module to `Provider`).
    #
    # :nodoc:
    abstract class Interceptor
      abstract def active? : Bool

      abstract def complete(provider : Provider, messages : Array(Message), *, model : Model,
                            on_chunk : Protocol::ChunkHandler?, **options) : Message?
      abstract def embed(provider : Provider, text : Protocol::EmbeddingInput, *, model : String?,
                         **options) : Embedding?
      abstract def moderate(provider : Provider, input : Protocol::ModerationInput, *, model : String?,
                            **options) : Moderation?
      abstract def research_later(provider : Provider, prompt : String, **options) : ResearchJob?
      abstract def find_research_job(id : String) : ResearchJob?
      abstract def paint(provider : Provider, prompt : String, *, model : String?,
                         **options) : Image | Array(Image) | Nil
      abstract def animate_later(provider : Provider, prompt : String?, *, model : String?, **options) : VideoJob?
      abstract def find_video_job(id : String) : VideoJob?
      abstract def speak(provider : Provider, input : String, *, model : String?,
                         on_chunk : Proc(SpeechChunk, Nil)?, **options) : Speech?
      abstract def transcribe(provider : Provider, audio_file : Protocol::FileSource, *, model : String?,
                              on_chunk : Proc(TranscriptionChunk, Nil)?, **options) : Transcription?
      abstract def ocr(provider : Provider, file : Protocol::FileSource, *, model : String?, **options) : OCR?
      abstract def rerank(provider : Provider, query : String, documents : CrystalLLM::Rerank::Documents,
                          *, model : String?,
                          **options) : Rerank?
      abstract def judge(provider : Provider, input : JSON::Any | String | Nil, *, model : Model?,
                         model_id : String?, **options) : Judgment?
    end

    # Each subclass has its own copy of a Crystal class variable, so this
    # one is only read and written as `Provider.interceptor`.
    #
    # :nodoc:
    class_property interceptor : Interceptor? = nil

    # :nodoc:
    def initialize(@config : Configuration)
      ensure_configured! unless Provider.interceptor.try(&.active?)
      connection
    end

    # The provider's HTTP connection. A subclass that signs its requests
    # assigns its own to `@connection` after calling `super` in
    # `initialize`.
    #
    # :nodoc:
    def connection : Transport::Connection
      @connection ||= Transport::Connection.new(self, @config)
    end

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

    # The configuration's `request_headers` with `headers` over them, for
    # requests that bypass the provider's connection.
    #
    # :nodoc:
    def request_headers : Hash(String, String)
      own = headers
      names = own.keys.map(&.downcase)
      @config.request_headers.reject { |name, _| names.includes?(name.downcase) }.merge(own)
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

    # Returns the provider slug, delegating to `Provider.slug`.
    def slug : String
      self.class.slug
    end

    # Returns the human-readable provider name, delegating to
    # `Provider.display_name`.
    #
    # :nodoc:
    def name : String
      self.class.display_name
    end

    # :nodoc:
    def capabilities : CapabilityAugmenter?
      self.class.capabilities
    end

    # :nodoc:
    def configuration_requirements : Array(String)
      self.class.configuration_requirements
    end

    # :nodoc:
    def same_credentials?(other : Provider) : Bool
      settings == other.settings
    end

    # :nodoc:
    def transcription_done_event_required? : Bool
      false
    end

    # :nodoc:
    def original_image_detail? : Bool
      false
    end

    # :nodoc:
    def protocols : Hash(String, Protocol.class)
      self.class.protocols
    end

    # Returns the protocol class to use for *model*. Override to route
    # between registered protocols per model or request operation. An
    # explicit `protocol:` override on the chat or the provider's
    # `<slug>_protocol` configuration option takes precedence over this
    # hook.
    #
    #     def protocol_for(model : Model?, request : Request) : Protocol.class
    #       model.try(&.id.matches?(/audio|realtime/)) ? fetch_protocol("chat_completions") : super
    #     end
    def protocol_for(model : Model?, request : Request) : Protocol.class
      default_protocol
    end

    # Runs a chat completion, streaming each Chunk to the block.
    #
    # :nodoc:
    def complete(messages : Array(Message), **options, &block : Chunk ->) : Message
      complete(messages, **options, on_chunk: block)
    end

    # Runs a chat completion and returns the assistant's Message. With
    # *on_chunk* the response is streamed.
    #
    # :nodoc:
    def complete(messages : Array(Message), *, tools : Hash(String, Tool), temperature : Float64?, model : Model,
                 provider_options : Protocol::Payload = Protocol::Payload.new,
                 headers : Protocol::Headers = Protocol::Headers.new, schema : Protocol::Payload? = nil,
                 max_output_tokens : Int? = nil, thinking : Thinking::Config? = nil, citations : Bool = false,
                 caching : Protocol::Caching = nil, tool_prefs : Protocol::Payload? = nil,
                 protocol : String | Symbol | Nil = nil,
                 before_request : Array(Protocol::BeforeRequest) = [] of Protocol::BeforeRequest,
                 usage_recorder : Protocol::UsageRecorder? = nil,
                 progress_recorder : Protocol::ProgressRecorder? = nil,
                 provider_tools : Array(Tools::ProviderTools::Entry) = [] of Tools::ProviderTools::Entry,
                 compaction : Protocol::Payload? = nil, end_user : String? = nil,
                 on_chunk : Protocol::ChunkHandler? = nil) : Message
      Provider.interceptor.try(&.complete(self, messages, model: model, on_chunk: on_chunk, tools: tools,
        temperature: temperature, provider_options: provider_options, headers: headers, schema: schema,
        max_output_tokens: max_output_tokens, thinking: thinking, citations: citations, caching: caching,
        tool_prefs: tool_prefs, provider_tools: provider_tools, compaction: compaction, end_user: end_user)).try { |result| return result }

      protocol_class = resolve_protocol(protocol, model, Request.new(tools: tools, schema: schema,
        thinking: thinking, tool_prefs: tool_prefs, citations: citations, provider_tools: provider_tools,
        messages: messages))
      protocol_class.new(self, model).complete(
        messages,
        tools: tools,
        provider_tools: provider_tools,
        tool_prefs: tool_prefs,
        temperature: temperature,
        max_output_tokens: max_output_tokens.try(&.to_i64),
        provider_options: provider_options,
        headers: headers,
        schema: schema,
        thinking: thinking,
        citations: citations,
        caching: caching,
        compaction: compaction,
        end_user: end_user,
        before_request: before_request,
        usage_recorder: usage_recorder,
        progress_recorder: progress_recorder,
        on_chunk: on_chunk
      )
    end

    # :nodoc:
    def tool_search?(model : Model, *, protocol : String | Symbol | Nil = nil) : Bool
      preprocessing_protocol(protocol, model).tool_search?
    end

    # :nodoc:
    def program_waiting?(messages : Array(Message), *, model : Model, protocol : String | Symbol | Nil = nil) : Bool
      preprocessing_protocol(protocol, model).program_waiting?(messages)
    end

    # :nodoc:
    def background_tool_calls?(model : Model, *, protocol : String | Symbol | Nil = nil) : Bool
      preprocessing_protocol(protocol, model).background_tool_calls?
    end

    # :nodoc:
    def server_compaction?(compaction : Protocol::Payload, *, model : Model,
                           protocol : String | Symbol | Nil = nil) : Bool
      preprocessing_protocol(protocol, model).server_compaction?(compaction)
    end

    # :nodoc:
    def manual_compaction?(compaction : Protocol::Payload, *, model : Model,
                           protocol : String | Symbol | Nil = nil) : Bool
      resolve_protocol(protocol, model).new(self, model).manual_compaction?(compaction)
    end

    # :nodoc:
    def closes_tool_sequence?(tool_call : ToolCall, response : Message, *, model : Model,
                              protocol : String | Symbol | Nil = nil) : Bool
      resolve_protocol(protocol, model).new(self, model).closes_tool_sequence?(tool_call, response)
    end

    # :nodoc:
    def skipped_tool_call_error(tool_call : ToolCall, *, model : Model,
                                protocol : String | Symbol | Nil = nil) : String?
      resolve_protocol(protocol, model).new(self, model).skipped_tool_call_error(tool_call)
    end

    # :nodoc:
    def tool_approval_response(tool_call : ToolCall, *, approved : Bool, model : Model,
                               protocol : String | Symbol | Nil = nil, note : String? = nil) : Message
      resolve_protocol(protocol, model).new(self, model).tool_approval_response(tool_call, approved: approved,
        note: note)
    end

    # :nodoc:
    def compact(messages : Array(Message), *, model : Model, protocol : String | Symbol | Nil = nil,
                headers : Protocol::Headers = Protocol::Headers.new,
                before_request : Array(Protocol::BeforeRequest) = [] of Protocol::BeforeRequest,
                usage_recorder : Protocol::UsageRecorder? = nil) : Message
      resolve_protocol(protocol, model).new(self, model).compact(
        messages, headers: headers, before_request: before_request, usage_recorder: usage_recorder
      )
    end

    # Renders the payload of a chat request without sending it.
    #
    # :nodoc:
    def render(messages : Array(Message), *, tools : Hash(String, Tool), temperature : Float64?, model : Model,
               provider_options : Protocol::Payload = Protocol::Payload.new, schema : Protocol::Payload? = nil,
               thinking : Thinking::Config? = nil, max_output_tokens : Int? = nil, citations : Bool = false,
               caching : Protocol::Caching = nil, tool_prefs : Protocol::Payload? = nil,
               protocol : String | Symbol | Nil = nil,
               before_request : Array(Protocol::BeforeRequest) = [] of Protocol::BeforeRequest,
               provider_tools : Array(Tools::ProviderTools::Entry) = [] of Tools::ProviderTools::Entry,
               compaction : Protocol::Payload? = nil, end_user : String? = nil) : Protocol::Payload
      protocol_class = resolve_protocol(protocol, model, Request.new(tools: tools, schema: schema,
        thinking: thinking, tool_prefs: tool_prefs, citations: citations, provider_tools: provider_tools,
        messages: messages))
      protocol_class.new(self, model).render(
        messages,
        tools: tools,
        provider_tools: provider_tools,
        tool_prefs: tool_prefs,
        temperature: temperature,
        max_output_tokens: max_output_tokens.try(&.to_i64),
        provider_options: provider_options,
        schema: schema,
        thinking: thinking,
        citations: citations,
        caching: caching,
        compaction: compaction,
        end_user: end_user,
        before_request: before_request
      )
    end

    # :nodoc:
    def count_tokens(messages : Array(Message), *, model : Model, tools : Hash(String, Tool) = {} of String => Tool,
                     tool_prefs : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                     schema : Protocol::Payload? = nil, citations : Bool = false, caching : Protocol::Caching = nil,
                     protocol : String | Symbol | Nil = nil) : Int64
      protocol_class = resolve_protocol(protocol, model, Request.new(tools: tools, schema: schema,
        thinking: thinking, tool_prefs: tool_prefs, citations: citations))
      protocol_class.new(self, model).count_tokens(
        messages,
        tools: tools,
        tool_prefs: tool_prefs,
        thinking: thinking,
        schema: schema,
        citations: citations,
        caching: caching
      )
    end

    # :nodoc:
    def fallback_caching(caching : Hash(String, JSON::Any), *, model : Model,
                         protocol : String | Symbol | Nil = nil) : Hash(String, JSON::Any)
      preprocessing_protocol(protocol, model).fallback_caching(caching)
    end

    # :nodoc:
    def cache_key?(*, model : Model, protocol : String | Symbol | Nil = nil) : Bool
      preprocessing_protocol(protocol, model).cache_key?
    end

    # :nodoc:
    def preprocess_messages(messages : Array(Message), *, model : Model, protocol : String | Symbol | Nil = nil,
                            unsupported_attachment : Protocol::UnsupportedAttachmentHandler? = nil) : Array(Message)
      preprocessor = preprocessing_protocol(protocol, model)
      messages.map { |message| preprocessor.preprocess_message(message, unsupported_attachment: unsupported_attachment) }
    end

    # :nodoc:
    def discard_missing_uploads(messages : Array(Message), error : Error, *, model : Model,
                                protocol : String | Symbol | Nil = nil) : Array(UploadedFile)
      preprocessing_protocol(protocol, model).discard_missing_uploads(messages, error)
    end

    # :nodoc:
    def batches? : Bool
      batch_protocol.batches?
    end

    # Submits *requests* as one batch. The description it returns names the
    # protocol that made it under "batch_protocol".
    #
    # :nodoc:
    def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
      protocol = batch_protocol_for(requests)
      ensure_batches_supported!(protocol)
      with_batch_protocol(protocol.new(self).create_batch(requests), protocol)
    end

    # :nodoc:
    def find_batch(id : String) : Protocol::Payload
      ensure_batches_supported!
      batch_protocol.new(self).find_batch(id)
    end

    # :nodoc:
    def cancel_batch(id : String) : Protocol::Payload
      ensure_batches_supported!
      batch_protocol.new(self).cancel_batch(id)
    end

    # :nodoc:
    def batch_results(id : String, *,
                      batch_protocol : Protocol.class | String | Symbol | Nil = nil) : Array(Batch::Result)
      protocol = resolve_batch_protocol(batch_protocol) || self.batch_protocol
      ensure_batches_supported!(protocol)
      protocol.new(self).batch_results(id)
    end

    # :nodoc:
    def batch_status(raw_status : String?, *, completed : Bool,
                     batch_protocol : Protocol.class | String | Symbol | Nil = nil) : String
      protocol = resolve_batch_protocol(batch_protocol) || self.batch_protocol
      ensure_batches_supported!(protocol)
      protocol.new(self).parse_batch_status(raw_status, completed: completed)
    end

    # :nodoc:
    def batch_cost(tokens : Tokens, *, model : Model?, category : String | Symbol = "text_tokens") : Cost
      standard = Cost.new(tokens: tokens, model: model, category: category)
      return standard if tokens.reported_cost || model.nil?

      pricing = model.pricing.category?(category.to_s) || Model::PricingCategory.new
      batch_tier = long_context_pricing?(pricing, tokens) ? nil : pricing.batch
      batch = batch_tier ? Cost.new(tokens: tokens, model: model, category: category, tier: "batch") : nil
      amounts = batch_cost_amounts(standard: standard, batch: batch, batch_tier: batch_tier, model: model)
      Cost.new(amounts: amounts, missing: batch_cost_missing(amounts, standard), reported: standard.tokens?)
    end

    # :nodoc:
    def batch_cost_missing(amounts : Cost::Amounts, standard : Cost) : Array(Cost::Component)
      amounts.compact_map do |component, amount|
        next unless amount.nil?

        component if standard.missing?(component) || standard.amount(component).try(&.positive?)
      end
    end

    # :nodoc:
    def batch_cost_amounts(*, standard : Cost, batch : Cost?, batch_tier : Model::PricingTier?,
                           model : Model) : Cost::Amounts
      amounts = Cost::Amounts.new
      BATCH_RATE_COMPONENTS.each do |component|
        amounts[component] = if batch && batch_tier && batch_rate(batch_tier, component)
                               batch.amount(component)
                             else
                               value = standard.amount(component)
                               multiplier = batch_cost_multiplier(model: model, component: component)
                               value && multiplier ? value * multiplier : nil
                             end
      end
      amounts
    end

    # The share of the standard price a batch request costs for *component*
    # on *model*, or nil when the registry's batch prices are all there is.
    #
    # :nodoc:
    def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
      nil
    end

    # :nodoc:
    def long_context_pricing?(pricing : Model::PricingCategory, tokens : Tokens) : Bool
      threshold = pricing.long_context_threshold
      return false unless pricing.long_context && threshold

      (tokens.input || 0_i64) + (tokens.cache_read || 0_i64) + (tokens.cache_write || 0_i64) > threshold
    end

    # :nodoc:
    def batch_protocol_name(protocol : Protocol.class) : String?
      protocols.key_for?(protocol)
    end

    # :nodoc:
    def files? : Bool
      protocols.has_key?("files")
    end

    # Returns a String naming the account that owns the files this provider
    # uploads, or nil to keep each upload within the process that made it.
    # The base implementation returns nil. A persisted chat reuses an upload
    # in later processes only under the same identity, so build it from what
    # decides where uploaded files live, such as the endpoint and API key,
    # an organization or project, or a storage bucket. Digest anything
    # secret, and leave out credentials that rotate, such as session tokens:
    #
    #     def account_identity : String?
    #       account_digest(api_base, @config.acme_api_key)
    #     end
    def account_identity : String?
      nil
    end

    # :nodoc:
    def list_models : Array(Model)
      listing_protocol.new(self).list_models
    end

    # :nodoc:
    def tokenize(text : String, *, model : Model?) : Tokenization
      protocol = resolve_protocol(nil, model, Request.new(operation: "tokenize"))
      protocol.new(self, model).tokenize(text, model: model_id_for(model))
    end

    # :nodoc:
    def embed(text : Protocol::EmbeddingInput, *, model : Model?, dimensions : Int32?, task_type : String? = nil,
              title : String? = nil, with sources = nil,
              provider_options : Protocol::Payload = Protocol::Payload.new) : Embedding
      Provider.interceptor.try(&.embed(self, text, model: model_id_for(model), dimensions: dimensions, task_type: task_type,
        title: title, with: sources, provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "embed")).new(self, model)
      protocol.reject_options("embed", task_type: task_type, title: title)
      protocol.embed(text, model: model_id_for(model), dimensions: dimensions, task_type: task_type, title: title,
        with: sources, provider_options: provider_options)
    end

    # :nodoc:
    def render_embedding(text : Protocol::EmbeddingInput, *, model : Model?,
                         dimensions : Int32? = nil) : Protocol::Payload
      protocol = resolve_protocol(nil, model, Request.new(operation: "embed"))
      protocol.new(self, model).render_embedding(text, model: model_id_for(model), dimensions: dimensions)
    end

    # :nodoc:
    def moderate(input : Protocol::ModerationInput, *, model : Model?, with sources = nil,
                 provider_options : Protocol::Payload = Protocol::Payload.new) : Moderation
      Provider.interceptor.try(&.moderate(self, input, model: model_id_for(model), with: sources,
        provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "moderate"))
      protocol.new(self, model).moderate(
        input, model: model_id_for(model), with: sources, provider_options: provider_options
      )
    end

    # :nodoc:
    def research_later(prompt : String, **options) : ResearchJob
      Provider.interceptor.try(&.research_later(self, prompt, **options)).try { |result| return result }

      fetch_protocol("research").new(self).create_research_job(prompt, **options)
    end

    # :nodoc:
    def find_research_job(id : String) : ResearchJob
      Provider.interceptor.try(&.find_research_job(id)).try { |result| return result }

      fetch_protocol("research").new(self).find_research_job(id)
    end

    # :nodoc:
    def paint(prompt : String, *, model : Model?, size : String?, count : Int32? = nil, with sources = nil, mask = nil,
              provider_options : Protocol::Payload = Protocol::Payload.new) : Image | Array(Image) | Nil
      Provider.interceptor.try(&.paint(self, prompt, model: model_id_for(model), size: size, count: count,
        with: sources, mask: mask, provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "paint")).new(self, model)
      protocol.reject_options("paint", count: (count && count > 1 ? count : nil))
      protocol.paint(prompt, model: model_id_for(model), size: size, count: count, with: sources, mask: mask,
        provider_options: provider_options)
    end

    # :nodoc:
    def animate_later(prompt : String?, *, model : Model?, with sources = nil,
                      extend source : Video | Protocol::FileSource | Nil = nil,
                      provider_options : Protocol::Payload = Protocol::Payload.new) : VideoJob
      Provider.interceptor.try(&.animate_later(self, prompt, model: model_id_for(model), with: sources,
        extend: source, provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "animate"))
      protocol.new(self, model).animate_later(
        prompt, model: model_id_for(model), with: sources, extend: source, provider_options: provider_options
      )
    end

    # :nodoc:
    def find_video_job(id : String, *, model : Model?) : VideoJob
      Provider.interceptor.try(&.find_video_job(id)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "animate"))
      protocol.new(self, model).find_video_job(id, model: model_id_for(model))
    end

    # Generates speech, streaming each SpeechChunk to the block.
    #
    # :nodoc:
    def speak(input : String, **options, &block : SpeechChunk ->) : Speech
      speak(input, **options, on_chunk: block)
    end

    # :nodoc:
    def speak(input : String, *, model : Model?, voice : String?, format : String?,
              voice_sample = nil, provider_options : Protocol::Payload = Protocol::Payload.new,
              on_chunk : Proc(SpeechChunk, Nil)? = nil) : Speech
      Provider.interceptor.try(&.speak(self, input, model: model_id_for(model), on_chunk: on_chunk, voice: voice,
        format: format, voice_sample: voice_sample, provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "speak")).new(self, model)
      unless voice_sample.nil?
        provider_options = Support::Utils.deep_merge(protocol.render_voice_sample(voice_sample), provider_options)
      end
      protocol.speak(
        input, model: model_id_for(model), voice: voice, format: format, provider_options: provider_options,
        on_chunk: on_chunk
      )
    end

    # Generates music or a sound effect. With *on_chunk* the audio is streamed.
    #
    # :nodoc:
    def compose(prompt : String, *, model : Model?, duration : Float64? = nil, format : String? = nil,
                with sources = nil, provider_options : Protocol::Payload = Protocol::Payload.new,
                on_chunk : Proc(CompositionChunk, Nil)? = nil) : Composition
      protocol = resolve_protocol(nil, model, Request.new(operation: "compose")).new(self, model)
      references = Attachment.wrap(sources, config: @config)
      protocol.reject_options("compose", duration: duration, with: (references.empty? ? nil : references))
      protocol.compose(prompt, model: model_id_for(model), duration: duration, format: format, with: references,
        provider_options: provider_options, on_chunk: on_chunk)
    end

    # Transcribes audio, streaming each TranscriptionChunk to the block.
    #
    # :nodoc:
    def transcribe(audio_file : Protocol::FileSource, **options, &block : TranscriptionChunk ->) : Transcription
      transcribe(audio_file, **options, on_chunk: block)
    end

    # :nodoc:
    def transcribe(audio_file : Protocol::FileSource, *, model : Model?,
                   language : CrystalLLM::Transcription::Language?,
                   format : String? = nil, timestamps : Protocol::Timestamps = nil,
                   speaker_names : Array(String)? = nil, speaker_references = nil,
                   provider_options : Protocol::Payload = Protocol::Payload.new, prompt : String? = nil,
                   temperature : Float64? = nil,
                   on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : Transcription
      Provider.interceptor.try(&.transcribe(self, audio_file, model: model_id_for(model), on_chunk: on_chunk,
        language: language, format: format, timestamps: timestamps, speaker_names: speaker_names,
        speaker_references: speaker_references, provider_options: provider_options, prompt: prompt,
        temperature: temperature)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "transcribe")).new(self, model)
      protocol.reject_options("transcribe", format: format, temperature: temperature, prompt: prompt,
        speaker_names: speaker_names, speaker_references: speaker_references,
        named_speakers: (speaker_names.nil? || speaker_names.empty? ? nil : speaker_names))
      options = protocol.render_transcription_options(timestamps: timestamps, format: format,
        streaming: !on_chunk.nil?)
      provider_options = Support::Utils.deep_merge(options, provider_options)
      protocol.transcribe(
        audio_file,
        model: model_id_for(model),
        language: language,
        format: format,
        speaker_names: speaker_names,
        speaker_references: speaker_references,
        provider_options: provider_options,
        prompt: prompt,
        temperature: temperature,
        on_chunk: on_chunk
      )
    end

    # :nodoc:
    def ocr(file : Protocol::FileSource, *, model : Model?, pages : Array(Int32)? = nil,
            provider_options : Protocol::Payload = Protocol::Payload.new) : OCR
      Provider.interceptor.try(&.ocr(self, file, model: model_id_for(model), pages: pages,
        provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "ocr"))
      protocol.new(self, model).ocr(file, model: model_id_for(model), pages: pages,
        provider_options: provider_options)
    end

    # :nodoc:
    def rerank(query : String, documents : CrystalLLM::Rerank::Documents, *, model : Model?, top_n : Int32? = nil,
               provider_options : Protocol::Payload = Protocol::Payload.new) : Rerank
      Provider.interceptor.try(&.rerank(self, query, documents, model: model_id_for(model), top_n: top_n,
        provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "rerank"))
      protocol.new(self, model).rerank(query, documents, model: model_id_for(model), top_n: top_n,
        provider_options: provider_options)
    end

    # :nodoc:
    def judge(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question), model : Model?,
              with sources = nil,
              provider_options : Protocol::Payload = Protocol::Payload.new) : Judgment
      Provider.interceptor.try(&.judge(self, input, model: model, model_id: model_id_for(model), questions: questions,
        with: sources, provider_options: provider_options)).try { |result| return result }

      protocol = resolve_protocol(nil, model, Request.new(operation: "judge"))
      protocol.new(self, model).judge(input, questions: questions, model: model_id_for(model), with: sources,
        provider_options: provider_options)
    end

    # :nodoc:
    def search(query : String, *, limit : Int32? = nil, domains : Array(String)? = nil, recency : String? = nil,
               provider_options : Protocol::Payload = Protocol::Payload.new) : WebSearch
      protocol = web_protocol("web search")
      protocol.reject_options("search", limit: limit, domains: domains, recency: recency)
      protocol.search(query, limit: limit, domains: domains, recency: recency, provider_options: provider_options)
    end

    # :nodoc:
    def fetch(url : String, *, provider_options : Protocol::Payload = Protocol::Payload.new) : WebPage
      web_protocol("web page fetching").fetch(url, provider_options: provider_options)
    end

    # :nodoc:
    def upload_file(file : Protocol::FileSource, *, filename : String? = nil, purpose : String? = nil,
                    expires_in : Int? = nil, uri : String? = nil, content_type : String? = nil,
                    provider_options : Protocol::Payload = Protocol::Payload.new) : UploadedFile
      protocol = files_protocol
      protocol.reject_options("upload", purpose: purpose, expires_in: expires_in, uri: uri)
      protocol.upload(file, filename: filename, purpose: purpose, expires_in: expires_in.try(&.to_i64), uri: uri,
        content_type: content_type, provider_options: provider_options)
    end

    # :nodoc:
    def cache_content(content : String?, *, model : Model?, ttl : Message::CacheTTL? = nil,
                      instructions : String? = nil, with sources = nil) : CachedContent
      protocol = resolve_protocol(nil, model, Request.new(operation: "cache"))
      protocol.new(self, model).cache_content(
        content, model: model_id_for(model), ttl: ttl, instructions: instructions, with: sources
      )
    end

    # :nodoc:
    def find_cache(name : String) : CachedContent
      default_protocol.new(self).find_cache(name)
    end

    # :nodoc:
    def delete_cache(name : String) : Bool
      default_protocol.new(self).delete_cache(name)
    end

    # :nodoc:
    def extend_cache(name : String, *, ttl : Message::CacheTTL?) : CachedContent
      default_protocol.new(self).extend_cache(name, ttl: ttl)
    end

    # :nodoc:
    def find_file(file_id : String) : UploadedFile
      files_protocol.find(file_id)
    end

    # Returns the bytes of an uploaded file, as a String holding them.
    #
    # :nodoc:
    def download_file(file_id : String) : String
      files_protocol.download(file_id)
    end

    # :nodoc:
    def list_file_uris(uri : String) : Array(String)
      files_protocol.list_uris(uri)
    end

    # The files the provider stores, fetched page by page.
    #
    # :nodoc:
    def list_files(*, uri : String? = nil) : Iterator(UploadedFile)
      protocol = files_protocol("file listing")
      protocol.reject_options("list", uri: uri)
      protocol.list(uri: uri)
    end

    # Returns the provider's response to the deletion.
    #
    # :nodoc:
    def delete_file(file_id : String) : Transport::Response?
      Protocol::StoredUploads.delete_file(self, files_protocol("file deletion"), file_id)
    end

    # :nodoc:
    def create_vector_store(name : String, *,
                            provider_options : Protocol::Payload = Protocol::Payload.new) : VectorStore
      vector_stores_protocol.create_vector_store(name, provider_options: provider_options)
    end

    # :nodoc:
    def find_vector_store(id : String) : VectorStore
      vector_stores_protocol.find_vector_store(id)
    end

    # :nodoc:
    def list_vector_stores : Array(VectorStore)
      vector_stores_protocol.list_vector_stores
    end

    # :nodoc:
    def delete_vector_store(id : String) : Nil
      vector_stores_protocol.delete_vector_store(id)
    end

    # :nodoc:
    def add_vector_store_document(store_id : String, file : Protocol::FileSource, *,
                                  attributes : Protocol::Payload = Protocol::Payload.new) : VectorStore::Document
      vector_stores_protocol.add_vector_store_document(store_id, file, attributes: attributes)
    end

    # :nodoc:
    def remove_vector_store_document(store_id : String, document_id : String) : Nil
      vector_stores_protocol.remove_vector_store_document(store_id, document_id)
    end

    # :nodoc:
    def list_vector_store_documents(store_id : String) : Array(VectorStore::Document)
      vector_stores_protocol.list_vector_store_documents(store_id)
    end

    # :nodoc:
    def create_voice(sample : Protocol::FileSource, *, name : String, consent : Protocol::FileSource? = nil,
                     language : String? = nil,
                     provider_options : Protocol::Payload = Protocol::Payload.new) : Voice
      voices_protocol.create_voice(sample, name: name, consent: consent, language: language,
        provider_options: provider_options)
    end

    # :nodoc:
    def find_voice(id : String) : Voice
      voices_protocol.find_voice(id)
    end

    # :nodoc:
    def list_voices : Array(Voice)
      voices_protocol.list_voices
    end

    # :nodoc:
    def delete_voice(id : String) : Nil
      voices_protocol.delete_voice(id)
    end

    # The value of each of the provider's configuration options, as text, and
    # the request headers sent beside them.
    #
    # :nodoc:
    def settings : Array(String?)
      settings = self.class.configuration_options.map { |option| @config.setting?(option) }
      @config.request_headers.each { |name, value| settings << name << value }
      settings
    end

    # :nodoc:
    def configured? : Bool
      self.class.configured?(@config)
    end

    # :nodoc:
    def local? : Bool
      self.class.local?
    end

    # :nodoc:
    def assume_models_exist? : Bool
      self.class.assume_models_exist?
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

    # Returns the kind of Error for an HTTP *status* the provider uses in its
    # own way, or nil to use the shared status mapping.
    #
    # :nodoc:
    def error_class_for(status : Int32) : Transport::ErrorMiddleware::ErrorClass?
      nil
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

    # Registers *protocol_class* under *name*. The first registered protocol
    # becomes the provider's default. Pass *batches* to compose batch
    # operations into the registered protocol.
    #
    #     protocol :chat_completions, ChatCompletions
    #     protocol :responses, Protocols::Responses, batches: Protocols::Responses::Batches
    #
    # With *batches*, the registered class is a subclass of *protocol_class*
    # that includes the module, defined inside the provider as
    # `<Name>WithBatches` (`ResponsesWithBatches`).
    macro protocol(name, protocol_class, batches = nil)
      {% if batches %}
        # :nodoc:
        class {{ name.id.stringify.camelcase.id }}WithBatches < {{ protocol_class }}
          include {{ batches }}
        end

        register_protocol({{ name.id.stringify }}, {{ name.id.stringify.camelcase.id }}WithBatches)
      {% else %}
        register_protocol({{ name.id.stringify }}, {{ protocol_class }})
      {% end %}
    end

    # What the `protocol` macro expands to.
    #
    # :nodoc:
    def self.register_protocol(name : String | Symbol, protocol_class : Protocol.class) : Protocol.class
      registry = (@@protocols[self] ||= {} of String => Protocol.class)
      @@default_protocols[self] = name.to_s if registry.empty?
      registry[name.to_s] = protocol_class
    end

    # The name of the provider's default protocol: the first it registered.
    #
    # :nodoc:
    def self.default_protocol : String?
      @@default_protocols[self]?
    end

    # The provider's protocols by name. A provider subclass does not
    # inherit its parent's.
    #
    # :nodoc:
    def self.protocols : Hash(String, Protocol.class)
      @@protocols[self] ||= {} of String => Protocol.class
    end

    # Returns the provider slug, a short lowercase string that identifies
    # the provider and prefixes its configuration keys. Set by `register`,
    # or derived from the class name.
    def self.slug : String
      @@slugs[self]? || name.split("::").last.downcase
    end

    # :nodoc:
    def self.slug=(slug : String)
      @@slugs[self] = slug
    end

    # Returns the human-readable provider name, derived from the class
    # name. Override for custom branding.
    def self.display_name : String
      name.split("::").last
    end

    # Returns the provider's narrow model capability augmenter, or nil when
    # models.dev and the provider listing are sufficient.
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

    # Returns whether turning thinking off on *model_id* leaves it thinking
    # between tool calls. Providers that serve such models override it.
    #
    # Divergence: ruby_llm asks `respond_to?(:between_tools_off?)`; a
    # default here keeps the provider class a single virtual type, where the
    # narrowed union of the classes that define it does not compile.
    #
    # :nodoc:
    def self.between_tools_off?(model_id : String) : Bool
      false
    end

    # Returns the multiple of the input price that a prompt cache write
    # with lifetime *ttl* costs on *model_id*, or nil when the registry's
    # cache-write price applies. Providers whose models.dev cache-write
    # price covers only the default lifetime override it.
    #
    # :nodoc:
    def self.cache_write_input_multiplier(model_id : String, ttl : String) : Float64?
      nil
    end

    # :nodoc:
    def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                              provider_model : Model? = nil) : Model?
      nil
    end

    # The id CrystalLLM registers for a models.dev entry. Providers whose
    # catalog spells ids differently from models.dev override this.
    #
    # :nodoc:
    def self.models_dev_model_id(id : String) : String
      id
    end

    # The models.dev provider ids whose catalogs list this provider's
    # models. Empty for a provider models.dev does not list.
    #
    # :nodoc:
    def self.models_dev_provider_ids : Array(String)
      [] of String
    end

    # The provider's `gen_ai.provider.name` in the OpenTelemetry GenAI
    # conventions. Providers the conventions name differently override this.
    #
    # :nodoc:
    def self.open_telemetry_name : String
      slug
    end

    # Returns the configuration keys that must be set before the provider
    # is usable. The base implementation returns an empty array.
    #
    #     def self.configuration_requirements : Array(String)
    #       %w[acme_api_key]
    #     end
    def self.configuration_requirements : Array(String)
      [] of String
    end

    # Returns every configuration key the provider contributes. The
    # provider's file declares each one, and `<slug>_protocol`, on
    # `Configuration`. The base implementation returns an empty array.
    #
    #     def self.configuration_options : Array(String)
    #       %w[acme_api_key acme_api_base]
    #     end
    def self.configuration_options : Array(String)
      [] of String
    end

    # Returns whether the provider talks to a locally hosted service. The
    # base implementation returns false. Local providers such as Ollama
    # return true.
    def self.local? : Bool
      false
    end

    # :nodoc:
    def self.remote? : Bool
      !local?
    end

    # Returns whether the provider accepts model ids missing from the model
    # registry. The base implementation returns false.
    def self.assume_models_exist? : Bool
      false
    end

    # Returns whether *operation* requires an inference model. Web search and
    # fetch run on the provider's own endpoints. Override for other endpoints
    # that operate on an explicitly configured resource.
    #
    # :nodoc:
    def self.model_required?(*, operation : String) : Bool
      !{"search", "fetch"}.includes?(operation)
    end

    # :nodoc:
    def self.configured?(config : Configuration) : Bool
      configuration_requirements.all? { |requirement| config.configured?(requirement) }
    end

    # Returns the part of *message* that holds its answer, as read by the
    # first of the provider's protocols that marks parts of a turn as
    # intermediate, or nil when none does. Such a protocol defines
    # `self.parse_answer_text(message)`.
    #
    # :nodoc:
    def self.answer_text(message : Message) : String?
      protocols.each_value do |protocol|
        text = protocol.parse_answer_text(message)
        return text if text
      end
      nil
    end

    # Returns the pages hosted web searches used for *message*, as read by
    # each of the provider's protocols that reports them. Such a protocol
    # defines `self.parse_web_sources(message)`.
    #
    # :nodoc:
    def self.web_sources(message : Message) : Array(WebSource)
      protocols.values.flat_map(&.parse_web_sources(message))
    end

    # Registers *provider_class* under the slug *name*, making it available
    # to `CrystalLLM.chat` and the other top-level helpers. Stamps the
    # class's slug and adds it to `providers`. A provider shard may pass the
    # path to its bundled model catalog.
    #
    #     CrystalLLM::Provider.register :acme, CrystalLLM::Providers::Acme
    #     CrystalLLM::Provider.register :acme, CrystalLLM::Providers::Acme,
    #       models: File.expand_path("../../models.json", __DIR__)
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

    # :nodoc:
    def self.resolve(name : String | Symbol) : Provider.class | Nil
      @@providers[name.to_s]?
    end

    # :nodoc:
    def self.resolve!(name : String | Symbol) : Provider.class
      @@providers[name.to_s]? ||
        raise Error.new("Unknown provider: #{name.inspect}. Available providers: #{@@providers.keys.join(", ")}")
    end

    # Resolves *model_id* to the id the registry stores it under for this
    # provider. Defaults to the id unchanged; providers whose catalog ids
    # differ from their request ids (Bedrock's region prefixes) override it.
    #
    # :nodoc:
    def self.resolve_registry_id(model_id : String, models : Models, config : Configuration? = nil) : String
      model_id
    end

    # Returns the id of the model that the deployment named *model_id*
    # runs, or nil when *model_id* is not a declared deployment. Providers
    # whose requests name deployments override it.
    #
    # :nodoc:
    def self.deployed_model_id(model_id : String, config : Configuration? = nil) : String?
      nil
    end

    # Returns the global registry of providers, mapping slugs to provider
    # classes.
    def self.providers : Hash(String, Provider.class)
      @@providers
    end

    # :nodoc:
    def self.model_registry_files : Hash(String, String)
      @@model_registry_files
    end

    # :nodoc:
    def self.configured_providers(config : Configuration) : Array(Provider.class)
      @@providers.values.select(&.configured?(config))
    end

    # :nodoc:
    def self.configured_remote_providers(config : Configuration) : Array(Provider.class)
      @@providers.values.select { |provider| provider.remote? && provider.configured?(config) }
    end

    private def ensure_batches_supported!(protocol : Protocol.class = batch_protocol) : Nil
      raise Error.new("#{slug} doesn't support batch requests") unless protocol.batches?
    end

    private def files_protocol(feature : String = "file uploads") : Protocol
      registered_protocol("files", feature)
    end

    private def vector_stores_protocol : Protocol
      registered_protocol("vector_stores", "vector stores")
    end

    private def voices_protocol : Protocol
      registered_protocol("voices", "custom voices")
    end

    private def web_protocol(feature : String) : Protocol
      registered_protocol("web", feature, owner: name)
    end

    # The protocol registered under the fixed name *name*, for a *feature*
    # only some providers have.
    private def registered_protocol(name : String, feature : String, *, owner : String = slug) : Protocol
      protocol = protocols[name]? || raise Error.new("#{owner} doesn't support #{feature}")
      protocol.new(self)
    end

    # Returns the protocol class a request goes through: the one named
    # *name* or by the `<slug>_protocol` option, or else what `protocol_for`
    # picks. Override to name a protocol for an operation before the lookup:
    #
    #     private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
    #                                  request : Request = Request.new) : Protocol.class
    #       name ||= "decisions" if request.operation == "judge"
    #       super
    #     end
    private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                 request : Request = Request.new) : Protocol.class
      explicit = name || configured_protocol
      explicit ? fetch_protocol(explicit) : protocol_for(model, request)
    end

    private def preprocessing_protocol(protocol : String | Symbol | Nil, model : Model?) : Protocol
      resolve_protocol(protocol, model, Request.new).new(self, model)
    end

    private def default_protocol : Protocol.class
      fetch_protocol(configured_protocol || self.class.default_protocol)
    end

    # The model catalog lives at the provider's own listing endpoint, which
    # the chat protocol override has no say over.
    private def listing_protocol : Protocol.class
      fetch_protocol(self.class.default_protocol)
    end

    private def batch_protocol : Protocol.class
      fetch_protocol(self.class.default_protocol)
    end

    private def batch_protocol_for(requests : Array(Protocol::Payload)) : Protocol.class
      batch_protocol
    end

    private def batch_protocol_for_name(name : String | Symbol) : Protocol.class | Nil
      protocol = protocols[name.to_s]?
      protocol if protocol && protocol.batches?
    end

    private def resolve_batch_protocol(protocol : Protocol.class | String | Symbol | Nil) : Protocol.class | Nil
      case protocol
      when Nil            then nil
      when String, Symbol then batch_protocol_for_name(protocol)
      else                     protocol
      end
    end

    private def with_batch_protocol(batch : Protocol::Payload, protocol : Protocol.class) : Protocol::Payload
      batch.merge({"batch_protocol" => JSON::Any.new(batch_protocol_name(protocol))})
    end

    private def configured_protocol : String?
      @config["#{slug}_protocol"]?
    end

    private def fetch_protocol(name : String | Symbol | Nil) : Protocol.class
      if protocols.empty?
        raise Error.new("#{self.class.display_name} has no protocols. A provider subclass does not inherit its " \
                        "parent's protocols, so declare them with `protocol`.")
      end

      protocols[name.to_s]? || raise Error.new(
        "#{name} is not a protocol of #{self.class.display_name}. Available: #{protocols.keys.join(", ")}")
    end

    private def model_id_for(model : Model | String | Nil) : String?
      model.is_a?(Model) ? model.id : model
    end

    # Returns the base URL *setting* holds, or *default*, as given. Raises
    # when it has no http(s) scheme or ends in one of the provider's
    # *endpoints*, since CrystalLLM adds those paths itself.
    private def configured_api_base(setting : String | Symbol, default : String? = nil, *,
                                    example : String? = default, endpoints : Regex? = nil) : String
      value = @config[setting.to_s]? || default
      endpoint = endpoints ? value.to_s.sub(/[?#].*/, "").chomp('/')[endpoints]? : nil
      return value if value && value.matches?(/\Ahttps?:\/\/[^\/?#]/i) && !endpoint

      raise ConfigurationError.new("#{setting} should look like #{example}" \
                                   "#{endpoint ? " (without #{endpoint})" : ", starting with http:// or https://"}, " \
                                   "got #{value.inspect}")
    end

    private def account_digest(*parts) : String
      values = parts.map(&.to_s).to_a
      @config.request_headers.map { |name, value| {name.downcase, value} }.sort.each { |pair| values.concat(pair) }
      Digest::SHA256.hexdigest(values.join('\0'))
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

    private def batch_rate(tier : Model::PricingTier, component : Cost::Component) : Float64?
      case component
      when .input?       then tier.input_per_million
      when .output?      then tier.output_per_million
      when .cache_read?  then tier.cache_read_input_per_million
      when .cache_write? then tier.cache_write_input_per_million
      when .thinking?    then tier.reasoning_output_per_million
      end
    end

    private def ensure_configured! : Nil
      return if configured?

      missing = configuration_requirements.reject { |requirement| @config.configured?(requirement) }
      config_block = String.build do |text|
        text << "CrystalLLM.configure do |config|\n"
        missing.each { |key| text << "  config." << key << " = ENV[\"" << key.upcase << "\"]?\n" }
        text << "end\n"
      end

      raise ConfigurationError.new(
        "#{name} provider is not configured. Add this to your initialization:\n\n#{config_block}")
    end

    # :nodoc:
    def inspect_attributes
      {slug: slug}
    end
  end
end
