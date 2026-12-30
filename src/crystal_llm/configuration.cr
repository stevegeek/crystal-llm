# ported from lib/ruby_llm/configuration.rb @ ruby_llm 2.3.0
require "log"

module CrystalLLM
  # A Configuration holds every CrystalLLM setting: provider credentials,
  # default models, timeouts, retries, logging, and the model registry. The
  # global instance is yielded by `CrystalLLM.configure` and available as
  # `CrystalLLM.config`.
  #
  #     CrystalLLM.configure do |config|
  #       config.openai_api_key = ENV["OPENAI_API_KEY"]?
  #       config.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]?
  #     end
  #
  # `CrystalLLM.context` yields an isolated copy for per-request or per-tenant
  # overrides.
  #
  # Provider credentials such as `openai_api_key` are declared by each provider.
  #
  # Assigning an empty or whitespace-only string to an optional (nilable)
  # option stores nil, so unset environment variables behave as if the option
  # was never set.
  #
  # Divergences from ruby_llm:
  # - ruby_llm's runtime `option` DSL is the compile-time `option` macro below:
  #   a typed getter, plus a setter that normalizes blank strings and counts
  #   the assignment in `revision`. Provider files reopen this class and
  #   declare their options with the same macro (or `nilable_string_option`),
  #   which replaces `register_provider_options`.
  # - Options are statically typed. A non-nilable option (for example
  #   `default_model`) cannot hold nil, so a blank string assigned to one is
  #   kept as given.
  # - Symbol values are Strings (`deprecation_behavior`, `sandbox_backend`).
  # - Environment variables are `CRYSTAL_LLM_LOG_FILE`, `CRYSTAL_LLM_DEBUG`,
  #   and `CRYSTAL_LLM_STREAM_DEBUG`.
  # - Not ported because they only concern Ruby or Rails: `faraday_adapter`
  #   and `broadcast_messages`.
  class Configuration
    # :nodoc:
    SECRET_OPTION = /_(key|secret|token|credentials)\z/

    # :nodoc:
    SECRET_HEADER = /(?:\A|[-_])(?:key|secret|token|authorization)\z/i

    # Instance variables that are bookkeeping, not options.
    private INTERNAL_STATE = %w[prices revision copy]

    # Declares an option: `option name : Type = default`.
    private macro option(declaration)
      @{{ declaration.var }} : {{ declaration.type }} = {{ declaration.value }}

      def {{ declaration.var }} : {{ declaration.type }}
        @{{ declaration.var }}
      end

      def {{ declaration.var }}=(value : {{ declaration.type }})
        {% if declaration.type.stringify.includes?("Nil") %}
          value = nil if value.is_a?(String) && value.strip.empty?
        {% end %}
        @{{ declaration.var }} = value
        @revision += 1
        value
      end
    end

    # Declares an optional String option that defaults to nil. Provider files
    # use it for credentials and endpoints.
    private macro nilable_string_option(name)
      option {{ name.id }} : String? = nil
    end

    # Counts the assignments to this configuration, so that what was derived
    # from it can tell when to derive it again.
    #
    # :nodoc:
    getter revision : Int32 = 0

    # The prices set with `price`, keyed by `{provider, model}`.
    #
    # :nodoc:
    getter prices : Hash({String, String}, Hash(String, JSON::Any)) = {} of {String, String} => Hash(String, JSON::Any)

    @copy : Bool = false

    # System-level options are declared here. Provider-specific options are
    # declared by each provider file.

    # The model id used by `CrystalLLM.chat` when no model is given.
    option default_model : String = "gpt-6.1-sol"

    # The model id used by `CrystalLLM.embed` when no model is given.
    option default_embedding_model : String = "text-embedding-3-small"

    # The model id used by `CrystalLLM.moderate` when no model is given.
    option default_moderation_model : String = "omni-moderation-latest"

    # The model id used by `CrystalLLM.judge` and Judge when no model is given.
    option default_judgment_model : String = "jev-latest"

    # The model id used by `CrystalLLM.paint` when no model is given.
    option default_image_model : String = "gpt-image-2"

    # The model id used by `CrystalLLM.speak` when no model is given.
    option default_speech_model : String = "gpt-4o-mini-tts-2025-12-15"

    # The model id used by `CrystalLLM.compose` when no model is given.
    option default_composition_model : String = "lyria-3.5"

    # The model id used by `CrystalLLM.transcribe` when no model is given.
    option default_transcription_model : String = "gpt-transcribe"

    # The model id used by `CrystalLLM.ocr` when no model is given.
    option default_ocr_model : String = "mistral-ocr-latest"

    # The model id used by `CrystalLLM.animate` when no model is given.
    option default_video_model : String = "grok-imagine-video-1.5"

    # The provider used by `CrystalLLM.search` when no provider is given.
    # Default: nil, so `CrystalLLM.search` needs a `provider:` until you set
    # one.
    option default_search_provider : String? = nil

    # :ditto:
    def default_search_provider=(provider : Symbol)
      self.default_search_provider = provider.to_s
    end

    # The provider used by `CrystalLLM.fetch` when no provider is given.
    # Default: nil, so `CrystalLLM.fetch` needs a `provider:` until you set
    # one.
    option default_fetch_provider : String? = nil

    # :ditto:
    def default_fetch_provider=(provider : Symbol)
      self.default_fetch_provider = provider.to_s
    end

    # Seconds `CrystalLLM.animate` waits for a video job to finish before
    # raising an error.
    option video_generation_timeout : Int32 | Float64 = 600

    # Seconds between status polls while `CrystalLLM.animate` waits for a
    # video job.
    option video_generation_poll_interval : Int32 | Float64 = 5

    # Path of the writable JSON cache holding the model registry. Defaults to
    # the operating system's user cache directory. The copy compiled into the
    # shard is used until this file exists.
    option model_registry_file : String? = Models::Registry.cache_path

    # Store object the model registry reads from and persists to. A store is a
    # `Models::Registry::Store`: it must define `read`, returning an array of
    # Model entries, and may define `write(registry)` to let `Models#refresh`
    # persist. Default: nil (use `model_registry_file`).
    option model_registry_store : Models::Registry::Store? = nil

    # The optional persistence adapter for batches, a `Batch::Store`,
    # installed by a persistence integration.
    #
    # :nodoc:
    option batch_store : Batch::Store? = nil

    # Store for the OAuth credentials of MCP servers, an
    # `MCP::OAuth::CredentialStore`: it reads, writes, and deletes them by
    # key, and a store that several processes share also overrides
    # `synchronize(key)`, running the block while no other process holds the
    # key, so only one of them refreshes a token at a time. Default: nil
    # (keep them in memory).
    option mcp_credential_store : MCP::OAuth::CredentialStore? = nil

    # The client name CrystalLLM gives when it registers with an MCP server's
    # authorization server.
    option mcp_client_name : String = "CrystalLLM"

    # The HTTPS URL of your OAuth client metadata document. Authorization
    # servers that support client ID metadata documents use it instead of
    # registering CrystalLLM.
    option mcp_client_id : String? = nil

    # Where code from a model runs by default, such as the code
    # `Chat#with_code_execution` executes: an `MXC::Sandbox` class or
    # instance, its class name as a String, or any sandbox `Sandbox`
    # describes. Nil (the default) means nothing runs locally.
    option sandbox : Sandbox::Value = nil

    # What isolates a sandbox on Linux: "bubblewrap", which gives each run its
    # own namespaces, or "landlock", which only restricts the files it can
    # open and runs without network access.
    option sandbox_backend : String = "bubblewrap"

    # Directory holding the packages declared with `Chat#with_code_execution`,
    # installed once and reused by every run. Defaults to a `packages`
    # directory in the operating system's user cache directory.
    option package_cache_dir : String? = Support::Utils.cache_directory.try { |directory| File.join(directory, "packages") }

    # Bytes a file that `Chat#with_code_execution`'s code writes may have and
    # still come back with the result. Default: 10 MB.
    option code_execution_max_file_size : Int64 = 10_i64 * 1024 * 1024

    # Converters that turn a chat's files into text, by MIME type, tried
    # before the built-in ones. A type may end in "/*", and "*/*" takes every
    # type. Each converter takes an Attachment and returns its text, or nil to
    # pass it on. See `FileStore::Converters`.
    #
    #     config.file_converters["image/*"] = CrystalLLM::FileStore::Converters::OCR.new
    #
    # A `FileStore::Converters::Registry`, where ruby_llm keeps a Hash; it is
    # also assigned a Hash or NamedTuple of patterns to converters.
    option file_converters : FileStore::Converters::Registry = FileStore::Converters::Registry.new

    # :ditto:
    def file_converters=(converters : Hash | NamedTuple) : FileStore::Converters::Registry
      self.file_converters = FileStore::Converters::Registry.from(converters)
    end

    # Keeps 1.x setup code compiling: the registry is always CrystalLLM-owned
    # in 2.0.
    #
    # :nodoc:
    def model_registry_class=(_value : String)
      CrystalLLM.deprecator.warn(
        "config.model_registry_class is ignored in CrystalLLM 2.0; remove it from your configuration"
      )
    end

    # :nodoc:
    def use_new_acts_as=(_value : Bool)
      CrystalLLM.deprecator.warn(
        "config.use_new_acts_as is ignored in CrystalLLM 2.0; remove it from your configuration"
      )
    end

    # Seconds to wait for a response before timing out.
    option request_timeout : Int32 = 300

    # Seconds to wait for a connection to open before timing out, or nil to
    # wait as long as `request_timeout`.
    option connect_timeout : Int32 | Float64 | Nil = nil

    # Seconds a streaming request may go without receiving a byte, from
    # sending the request or since the last chunk, before it fails with a
    # ConnectionError whose `timeout?` is true. Requests that don't stream
    # ignore it. Default: nil, which leaves streams to `request_timeout`.
    option stream_idle_timeout : Int32 | Float64 | Nil = nil

    # Number of times to retry failed requests.
    option max_retries : Int32 = 3

    # Initial delay in seconds before the first retry.
    option retry_interval : Float64 = 0.1

    # Multiplier applied to the retry delay after each attempt.
    option retry_backoff_factor : Int32 = 2

    # Random jitter factor applied to retry delays.
    option retry_interval_randomness : Float64 = 0.5

    # Longest delay in seconds to wait between retries, including delays
    # requested by the provider through rate-limit headers. When a provider
    # asks for a longer wait, the request fails immediately instead of
    # sleeping.
    option retry_max_interval : Int32 | Float64 = 30

    # Proxy URL for all requests, such as "http://proxy.example.com:8080".
    # When nil, each request takes the proxy the `http_proxy`,
    # `https_proxy`, and `no_proxy` environment variables name for it;
    # WebSocket connections take none from the environment.
    option http_proxy : String? = nil

    # Headers sent with every request to a provider's endpoints, such as an AI
    # gateway's credentials, as a Hash of names to values. The provider's own
    # headers and `Chat#with_headers` win over a header of the same name set
    # here. A header with a blank value is left out. Fetching URL attachments
    # and hosted media, MCP servers, and OAuth token endpoints don't get them.
    #
    #     CrystalLLM.context do |config|
    #       config.openai_api_base = "https://gateway.example.com/v1/openai"
    #       config.request_headers = {"X-Gateway-Key" => ENV["GATEWAY_KEY"]?}
    #     end
    @request_headers : Hash(String, String) = {} of String => String

    # :ditto:
    def request_headers : Hash(String, String)
      @request_headers
    end

    # :ditto:
    def request_headers=(headers : Hash | NamedTuple | Nil) : Hash(String, String)
      kept = {} of String => String
      headers.try &.each do |name, value|
        kept[name.to_s] = value.to_s unless value.to_s.blank?
      end
      @revision += 1
      @request_headers = kept
    end

    # TLS options for all requests: a `Transport::SSLOptions`, or a NamedTuple
    # of its keys, such as `{ca_file: "/certs/internal-ca.pem"}` or
    # `{verify: false}`. The options are immutable, so a context shares them
    # safely; a ready `context` given in them is shared too, so give each
    # configuration its own and leave it unchanged once used. WebSocket
    # connections raise ArgumentError when it is set.
    option ssl : Transport::SSLOptions? = nil

    def ssl=(options : NamedTuple)
      self.ssl = Transport::SSLOptions.from(options)
    end

    # How chats run multiple tool calls from one response: false for
    # sequential execution, true or a mode name for concurrent execution.
    option tool_concurrency : Bool | String = false

    # The shares of the context window every chat and agent keeps tool
    # results within, as `Chat#with_context_budget` takes them. A chat's or
    # agent's own budget wins, and nil there turns it off. Default: nil (no
    # budget). Assigning normalizes it, so an unknown option or a share out
    # of range raises ArgumentError at once.
    #
    #     config.context_budget = {per_result: 0.25, per_request: 0.7}
    @context_budget : Hash(String, JSON::Any)? = nil

    # :ditto:
    def context_budget : Hash(String, JSON::Any)?
      @context_budget
    end

    # :ditto:
    def context_budget=(budget : Hash | NamedTuple | Nil) : Hash(String, JSON::Any)?
      @revision += 1
      @context_budget = Chat::ContextBudget.normalize(budget)
    end

    # Seconds a persisted chat's run may go without progress, or a tool call
    # it runs may take, before another process treats it as crashed and
    # resumes it.
    option max_run_time : Int32 = 600

    # Whether oversized local attachments are uploaded to provider file
    # storage automatically.
    option auto_upload_large_files : Bool = true

    # Logger receiving CrystalLLM output. When set, it overrides `log_file`
    # and `log_level`.
    option logger : ::Log? = nil

    # Object receiving instrumentation events: an `Instrumenter`.
    option instrumenter : Instrumenter? = nil

    # How deprecation warnings are handled: "warn", "silence", or "raise".
    option deprecation_behavior : String = "warn"

    # How resolving a model the provider has deprecated is handled: "warn"
    # logs once per model, "silence" ignores it, and "raise" raises
    # DeprecationError, for example in CI.
    option model_deprecation_behavior : String = "warn"

    # :ditto:
    def model_deprecation_behavior=(behavior : Symbol)
      self.model_deprecation_behavior = behavior.to_s
    end

    # Whether `Error#message` leaves out what the provider wrote. When true, a
    # provider's error reads as its HTTP status, provider, and error code
    # only, because providers often quote the request back. The text stays on
    # `Error#provider_message` and the raw body on `Error#response_body`.
    option redact_error_messages : Bool = false

    # Whether Chat Completions responses that open with a
    # `<think>...</think>` block move that block into the message's thinking.
    option split_think_tags : Bool = false

    # Destination for the built-in logger, a path or an IO. Defaults to the
    # `CRYSTAL_LLM_LOG_FILE` environment variable when set, STDOUT otherwise.
    option log_file : String | IO = ENV["CRYSTAL_LLM_LOG_FILE"]?.try { |path| path.strip.empty? ? nil : path } || STDOUT

    # Severity of the built-in logger. Defaults to debug when the
    # `CRYSTAL_LLM_DEBUG` environment variable says yes ("true", "1", "yes",
    # or "on"), info otherwise.
    option log_level : ::Log::Severity = Configuration.env_says_yes?("CRYSTAL_LLM_DEBUG") ? ::Log::Severity::Debug : ::Log::Severity::Info

    # Whether raw streaming chunks are logged. Defaults to true when the
    # `CRYSTAL_LLM_STREAM_DEBUG` environment variable says yes.
    option log_stream_debug : Bool = Configuration.env_says_yes?("CRYSTAL_LLM_STREAM_DEBUG")

    # Whether request and response bodies are logged, including the bodies of
    # failed requests. Defaults to nil, which logs them when the logger is at
    # debug level. Set it to false to keep bodies out of a debug log.
    option log_bodies : Bool? = nil

    # Timeout in seconds for the regular expressions that scrub logged
    # payloads.
    #
    # Divergence: Ruby has a global `Regexp.timeout` to default to and to
    # enforce this; Crystal's Regex has neither, so the value is advisory.
    option log_regexp_timeout : Float64? = 1.0

    # Returns the names of all declared options, including options declared
    # by providers.
    def self.options : Array(String)
      {{ @type.instance_vars.map(&.name.stringify) }} - INTERNAL_STATE
    end

    # Sets what *model* costs on *provider*, in USD per million, in place of
    # the registry's prices. Use it when you pay another price than the list
    # price, or when the registry has none:
    #
    #     CrystalLLM.configure do |config|
    #       config.price "gpt-5.6-luna", provider: "azure",
    #         text_tokens: {standard: {input_per_million: 0.24, output_per_million: 1.44}}
    #       config.price "Cohere-rerank-v4.0-fast", provider: "azure",
    #         search_units: {standard: {input_per_million: 2000}}
    #     end
    #
    # The prices have the shape `Model#pricing` returns from `to_h`: a
    # category, then a tier, then the price.
    #
    # `text_tokens` takes the tiers `standard`, `batch`, and `long_context`,
    # each with `input_per_million`, `output_per_million`,
    # `cache_read_input_per_million`, `cache_write_input_per_million`, and
    # `reasoning_output_per_million`. Long-context rates come with
    # `long_context_threshold`, the prompt size in tokens above which they
    # apply, and the threshold replaces every context tier the registry lists:
    #
    #     config.price "gemini-3.1-pro-preview", provider: "gemini",
    #       text_tokens: {
    #         standard:               {input_per_million: 2, output_per_million: 12},
    #         long_context:           {input_per_million: 4, output_per_million: 18},
    #         long_context_threshold: 200_000,
    #       }
    #
    # `images` and `audio_tokens` take `standard` with `input_per_million` and
    # `output_per_million`. `embeddings` takes `standard` with
    # `input_per_million`. `characters`, `audio_seconds`, and `search_units`
    # take `standard` and `batch` with `input_per_million`.
    #
    # Each price replaces its own entry only. Prices you leave out stay as the
    # registry has them. A reasoning price the registry lists at the output
    # price follows a new output price. A model takes its prices under the id
    # you call it by, including an id the registry does not list. An unknown
    # key or a price that is not a number raises ArgumentError.
    #
    # `Model#pricing`, `Model#price`, and every Cost use the prices from then
    # on, and a registry refresh keeps them. They belong to the global
    # configuration: a context raises ConfigurationError.
    def price(model : String, *, provider : String | Symbol, **prices) : Nil
      if @copy
        raise ConfigurationError.new(
          "Set prices in CrystalLLM.configure: a context cannot price a model differently"
        )
      end

      key = {provider.to_s, model}
      updated = @prices.dup
      updated[key] = Support::Utils.deep_merge(@prices[key]? || {} of String => JSON::Any,
        Model::PriceOverride.parse(prices))
      @prices = updated
      @revision += 1
    end

    # A copy, as `CrystalLLM.context` makes one, may not set prices.
    def dup : self
      copy = super
      copy.mark_as_copy
      copy.copy_file_converters
      copy.copy_request_headers
      copy
    end

    protected def mark_as_copy : Nil
      @copy = true
    end

    # Copies file_converters too, so registering one on a context's copy,
    # `config.file_converters["image/*"] = ...`, leaves the original alone.
    protected def copy_file_converters : Nil
      @file_converters = @file_converters.dup
    end

    protected def copy_request_headers : Nil
      @request_headers = @request_headers.dup
    end

    # The values of the credential options and credential request headers set
    # on this configuration, which logging replaces before writing a line.
    #
    # :nodoc:
    def secret_values : Array(String)
      values = [] of String
      {% for ivar in @type.instance_vars %}
        {% if ivar.name.stringify =~ /_(key|secret|token|credentials)\z/ %}
          if (value = @{{ ivar.name }}).is_a?(String)
            values << value
          end
        {% end %}
      {% end %}
      request_headers.each { |name, value| values << value if name.matches?(SECRET_HEADER) }
      values
    end

    # Reads a String-typed option by its runtime name, or nil for an unknown
    # name or a non-String option. The Crystal analog of ruby_llm's
    # `config.public_send(option)`, for providers reading their own options.
    def []?(key : String) : String?
      {% begin %}
        case key
        {% for ivar in @type.instance_vars %}
          {% if ivar.type.stringify == "String" || ivar.type.stringify == "(String | Nil)" %}
            when {{ ivar.name.stringify }} then @{{ ivar.name }}
          {% end %}
        {% end %}
        else nil
        end
      {% end %}
    end

    # The value of the named option as text, or nil for an unset option or
    # an unknown name: what a provider's credentials are compared and
    # digested by, whatever their types.
    #
    # :nodoc:
    def setting?(key : String) : String?
      {% begin %}
        case key
        {% for ivar in @type.instance_vars %}
          when {{ ivar.name.stringify }}
            value = @{{ ivar.name }}
            value.nil? ? nil : value.to_s
        {% end %}
        else nil
        end
      {% end %}
    end

    # True when the named option is set (neither nil nor false): the Crystal
    # analog of ruby_llm's `config.send(requirement)` truthiness check.
    def configured?(key : String) : Bool
      {% begin %}
        case key
        {% for ivar in @type.instance_vars %}
          when {{ ivar.name.stringify }}
            value = @{{ ivar.name }}
            !value.nil? && value != false
        {% end %}
        else false
        end
      {% end %}
    end

    # Credentials stay out of console and log output: options whose names end
    # in `_id`, `_key`, `_secret`, `_token`, `_credentials`,
    # `_credential_provider`, or `_proxy` are left out, and so are the TLS
    # options and the request headers.
    #
    # :nodoc:
    def inspect(io : IO) : Nil
      io << "#<" << self.class.name
      {% begin %}
        {% shown = @type.instance_vars.reject { |ivar| ivar.name.stringify =~ /(_id|_key|_secret|_token|_credentials|_credential_provider|_proxy)\z/ || %w[ssl request_headers].includes?(ivar.name.stringify) } %}
        {% for ivar, index in shown %}
          io << {{ index == 0 ? " " : ", " }} << "@" << {{ ivar.name.stringify }} << "="
          @{{ ivar.name }}.inspect(io)
        {% end %}
      {% end %}
      io << ">"
    end

    # Whether the *name* environment variable is set to something that means
    # yes, so that `CRYSTAL_LLM_DEBUG=false` reads as off rather than as
    # merely set.
    protected def self.env_says_yes?(name : String) : Bool
      %w[true 1 yes on].includes?(ENV[name]?.to_s.strip.downcase)
    end
  end
end
