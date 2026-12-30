# ported from lib/ruby_llm/transport/connection.rb @ ruby_llm 2.3.0
require "http"
require "json"
require "uri"
require "../support/fiber_local"
require "../support/inspectable"
require "../support/process_cache"

module CrystalLLM
  module Transport
    # The HTTP connection of a provider: it sends requests to the provider's
    # API base with the provider's headers, and applies the configuration's
    # timeouts, retries, proxy, TLS options, and logging.
    #
    #     connection = Transport::Connection.new(provider, config)
    #     response = connection.post("chat/completions", payload, usage: tracker)
    #     response.status
    #     response.body["choices"]
    #
    # ruby_llm builds a Faraday connection with a middleware stack. Crystal
    # has no Faraday, so the stack is a `Client`: the same layers in the same
    # order, each a `Middleware`, over an `Adapter` that performs the request
    # with the standard library's HTTP client. See PORTING.md for the map.
    #
    # Divergences from ruby_llm:
    # - `Settings` has no `adapter`: there is one adapter.
    # - The `*_KEY` context symbols are typed properties of
    #   `Request::Options`.
    # - A payload is a `JSON::Any`, a `Hash(String, JSON::Any)`, a String
    #   that is already encoded, a `Multipart::Form`, or anything that
    #   answers `to_json`.
    #
    # :nodoc:
    class Connection
      include Support::Inspectable

      # A fallback set up by `with_fallback_ready`: answers whether an error
      # moves on to the fallback model.
      FALLBACK = Support::FiberLocal(Proc(Error, Bool)).new

      # The longest wait, in seconds, a rate-limited or overloaded model's
      # retry hint may ask for before a fallback takes the request instead.
      # Providers often ask for a second or two, which costs less than
      # moving to another model; waits of ten seconds or more are left to
      # a fallback when one is configured.
      FALLBACK_WAIT = 2

      # The key a shared `Client` is cached under: the provider, whether it
      # streams, and everything `build` reads.
      record Settings,
        provider : Provider.class,
        stream : Bool,
        api_base : String,
        timeout : Int32,
        connect_timeout : Int32 | Float64 | Nil,
        idle_timeout : Int32 | Float64 | Nil,
        proxy : String?,
        ssl : SSLOptions?,
        logger : ::Log,
        log_bodies : Bool,
        log_regexp_timeout : Float64?,
        max_retries : Int32,
        retry_interval : Float64,
        retry_max_interval : Int32 | Float64,
        retry_interval_randomness : Float64,
        retry_backoff_factor : Int32

      CACHE          = Support::ProcessCache(Settings, Client).new
      REDIRECTS      = [301, 302, 303, 307, 308]
      REDIRECT_LIMIT = 5

      # What a URL may hold (RFC 3986). Ruby's URI refuses anything else, where
      # Crystal's parses it as it comes.
      URL_CHARACTERS = /\A[A-Za-z0-9\-._~:\/?#\[\]@!$&'()*+,;=%]*\z/
      URL_HOST       = /\A(?:\[[^\[\]]+\]|[^\[\]]+)\z/

      # The counterpart of the Faraday connection: an API base and the
      # middleware stack built for one set of settings. Those that
      # `Connection.build` makes are shared by every request with the same
      # settings, so nothing about a single request is kept on them.
      class Client
        # Collects the middleware a `Connection.basic` block adds, in the
        # order Faraday applies it: first added, outermost.
        class Builder
          # :nodoc:
          getter layers = [] of Proc(Middleware, Middleware)

          # Adds a request encoder: `request :json` or `request :multipart`.
          def request(kind : Symbol) : Nil
            unless kind == :json || kind == :multipart
              raise ArgumentError.new("Unknown request middleware: #{kind.inspect}")
            end
            return if @encodes

            @encodes = true
            @layers << ->(app : Middleware) { EncodeRequest.new(app).as(Middleware) }
          end

          # Adds *middleware*, built with *options*:
          #
          #     faraday.use Transport::JsonResponse
          #     faraday.use Transport::ErrorMiddleware, provider: provider
          def use(middleware : T.class, **options) : Nil forall T
            @layers << ->(app : Middleware) { T.new(app, **options).as(Middleware) }
          end
        end

        # The URL relative paths resolve against, or nil for a client that
        # is only given full URLs.
        property url_prefix : URI?

        def initialize(@app : Middleware, url_prefix : String | URI | Nil = nil)
          @url_prefix = url_prefix.is_a?(String) ? URI.parse(url_prefix) : url_prefix
        end

        def get(url : String | URI, & : Request ->) : Response
          run_request("get", url, nil) { |request| yield request }
        end

        def get(url : String | URI) : Response
          run_request("get", url, nil) { }
        end

        def post(url : String | URI, payload = nil, & : Request ->) : Response
          run_request("post", url, Request.body_from(payload)) { |request| yield request }
        end

        def post(url : String | URI, payload = nil) : Response
          run_request("post", url, Request.body_from(payload)) { }
        end

        def patch(url : String | URI, payload = nil, & : Request ->) : Response
          run_request("patch", url, Request.body_from(payload)) { |request| yield request }
        end

        def patch(url : String | URI, payload = nil) : Response
          run_request("patch", url, Request.body_from(payload)) { }
        end

        def delete(url : String | URI, & : Request ->) : Response
          run_request("delete", url, nil) { |request| yield request }
        end

        def delete(url : String | URI) : Response
          run_request("delete", url, nil) { }
        end

        # Builds the request, lets the block adjust it, and sends it through
        # the stack.
        def run_request(method : String, url : String | URI, body : Body, & : Request ->) : Response
          request = Request.new(method, url.to_s, body)
          yield request
          env = Env.new(method, build_url(request.path, request.params), request_headers: request.headers,
            request_body: request.body, request: request.options)
          @app.call(env)
        end

        # The URL a request to *path* goes to. A relative path resolves
        # against `url_prefix` the way Faraday resolves it: under the
        # prefix's path, unless it starts with a slash, which replaces it.
        def build_url(path : String, params : Hash(String, String) = {} of String => String) : URI
          target = URI.parse(path)
          if (prefix = @url_prefix) && !target.absolute?
            base = prefix.dup
            base.path = "#{base.path}/" unless base.path.ends_with?('/')
            target = path.empty? ? base : base.resolve(target)
          end
          unless params.empty?
            query = target.query_params
            params.each { |name, value| query[name] = value }
            target.query = query.to_s
          end
          target
        end
      end

      getter provider : Provider
      getter config : Configuration

      # A bare client for requests that go to no provider API: it carries no
      # provider headers, does not retry, logs without bodies, and raises
      # `HTTPError` for a failed response. The block adds middleware, as the
      # block of ruby_llm's `Connection.basic` configures Faraday:
      #
      #     client = Transport::Connection.basic do |faraday|
      #       faraday.use Transport::JsonResponse
      #     end
      #     client.get("https://example.com/catalog.json").body
      #
      # *read_timeout* is how many seconds it waits for the next byte, the
      # request timeout by default.
      def self.basic(config : Configuration = CrystalLLM.config, *, read_timeout : Int32 | Float64 | Nil = nil,
                     & : Client::Builder ->) : Client
        builder = Client::Builder.new
        yield builder
        formatter = LogFormatter.new(config.logger || CrystalLLM.logger, bodies: false, errors: true)
        formatter.config = config
        app : Middleware = Adapter.new(Adapter::Options.new(
          timeout: config.request_timeout,
          connect_timeout: config.connect_timeout,
          read_timeout: read_timeout,
          proxy: config.http_proxy,
          ssl: config.ssl,
        ))
        builder.layers.reverse_each { |layer| app = layer.call(app) }
        app = RaiseError.new(app)
        app = Logger.new(app, formatter)
        Client.new(ReleaseRequest.new(app))
      end

      def self.basic(config : Configuration = CrystalLLM.config, *, read_timeout : Int32 | Float64 | Nil = nil) : Client
        basic(config, read_timeout: read_timeout) { }
      end

      # Fetches the body at *url* with no credentials, so a redirect to
      # another host carries none.
      def self.download(url : String | URI, config : Configuration = CrystalLLM.config) : Bytes
        connection = basic(config)
        uri = url.is_a?(URI) ? url : URI.parse(url)
        begin
          fetch_following_redirects(connection, uri) { |target| uri = target }
        rescue error : HTTPError
          raise failed_download(uri, error.response)
        rescue error : IO::Error | OpenSSL::Error
          raise ConnectionError.new("Download from #{uri.host} failed: #{error.message}", cause: error)
        end
      end

      private def self.fetch_following_redirects(connection : Client, uri : URI, & : URI ->) : Bytes
        response = connection.get(uri)
        REDIRECT_LIMIT.times do
          location = response.headers["Location"]?
          break unless REDIRECTS.includes?(response.status) && location

          uri = redirect_target(uri, location)
          yield uri
          response = connection.get(uri)
        end
        return response.body_bytes if response.success?

        raise failed_download(uri, response)
      end

      private def self.failed_download(uri : URI, response : Response) : Error
        Error.new("Download from #{uri.host} failed with status #{response.status}", response: response)
      end

      private def self.redirect_target(from : URI, location : String) : URI
        target = begin
          from.resolve(location) if location.ascii_only? && location.matches?(URL_CHARACTERS)
        rescue URI::Error
          nil
        end
        unless target && target.host.try { |host| host.empty? || host.matches?(URL_HOST) } != false
          raise Error.new("Download from #{from.host} redirected to an invalid URL")
        end
        return target if target.scheme == "https" || (target.scheme == "http" && from.scheme == "http")

        raise Error.new("Download from #{from.host} redirected to an unsafe #{target.scheme} URL")
      end

      def self.cache : Support::ProcessCache(Settings, Client)
        CACHE
      end

      # Runs the block with a fallback model ready to take over its
      # requests: *ready* answers whether an error moves on to it. Until the
      # block returns, a timeout or a failed connection is not retried on
      # the same model, nor an error whose retry hint asks for a wait
      # longer than FALLBACK_WAIT, when *ready* accepts the error.
      def self.with_fallback_ready(ready : Proc(Error, Bool)?, &)
        FALLBACK.with(ready) { yield }
      end

      # An `SSLOptions` is immutable, so it is its own snapshot: a value
      # changed afterwards reaches neither a cache key nor a client already
      # built.
      def self.ssl_snapshot(ssl : SSLOptions) : SSLOptions
        ssl
      end

      # The result is shared across fibers and contexts, so the middleware
      # stack is built now rather than lazily on the first request.
      def self.build(settings : Settings) : Client
        app : Middleware = Adapter.new(Adapter::Options.new(
          timeout: settings.timeout,
          connect_timeout: settings.connect_timeout,
          read_timeout: settings.idle_timeout,
          proxy: settings.proxy,
          ssl: settings.ssl,
        ))
        app = ErrorMiddleware.new(app)
        app = JsonResponse.new(app)
        app = SigningMiddleware.new(app)
        app = EncodeRequest.new(app)
        app = UsageMiddleware.new(app)
        app = setup_retry(app, settings)
        app = setup_logging(app, settings)
        Client.new(app, settings.api_base)
      end

      def initialize(@provider : Provider, @config : Configuration, *, api_base : String? = nil,
                     headers : Hash(String, String) = {} of String => String, signer : Signer? = nil)
        @headers = headers
        @signer = signer
        @api_base = api_base
        connection
      end

      # The client shared by every request with these settings in this
      # process. Looked up per request, so a request goes to the endpoint
      # configured for the credentials it carries. Streaming requests get
      # their own, which reads with `stream_idle_timeout`.
      def connection(*, stream : Bool = false) : Client
        settings = settings_for(stream)
        CACHE.fetch(settings) { Connection.build(settings) }
      end

      def post(url : String, payload, *, usage : Accounting::Usage::Tracker? = nil, idempotent : Bool = true,
               stream : Bool = false, &block : Request ->) : Response
        instrument_request("post", url) do
          connection(stream: stream).post(url, payload) do |request|
            prepare(request)
            request.options.usage_tracker = usage if usage
            request.options.idempotent = false unless idempotent
            block.call(request)
            apply_request_headers(request)
          end
        end
      end

      def post(url : String, payload, *, usage : Accounting::Usage::Tracker? = nil, idempotent : Bool = true,
               stream : Bool = false) : Response
        post(url, payload, usage: usage, idempotent: idempotent, stream: stream) { }
      end

      def get(url : String, *, raw : Bool = false, &block : Request ->) : Response
        instrument_request("get", url) do
          connection.get(url) do |request|
            prepare(request)
            request.options.raw_body = true if raw
            block.call(request)
            apply_request_headers(request)
          end
        end
      end

      def get(url : String, *, raw : Bool = false) : Response
        get(url, raw: raw) { }
      end

      def patch(url : String, payload, &block : Request ->) : Response
        instrument_request("patch", url) do
          connection.patch(url, payload) do |request|
            prepare(request)
            block.call(request)
            apply_request_headers(request)
          end
        end
      end

      def patch(url : String, payload) : Response
        patch(url, payload) { }
      end

      def delete(url : String, &block : Request ->) : Response
        instrument_request("delete", url) do
          connection.delete(url) do |request|
            prepare(request)
            block.call(request)
            apply_request_headers(request)
          end
        end
      end

      def delete(url : String) : Response
        delete(url) { }
      end

      private def instrument_request(method : String, url : String, &block : -> Response) : Response
        payload = Support::Instrumentation::Payload{
          "provider" => @provider.slug,
          "method"   => method,
          "url"      => url,
        }

        CrystalLLM.instrument("request.crystal_llm", payload, config: @config) do |event|
          response = ReleaseRequest.release(LogFormatter.with_config(@config) { block.call })
          event["status"] = response.status
          response
        rescue error : Error
          ReleaseRequest.release(error.response)
          raise error
        end
      end

      # :nodoc:
      def settings_for(stream : Bool) : Settings
        logger = @config.logger || CrystalLLM.logger
        log_bodies = @config.log_bodies
        Settings.new(
          provider: @provider.class,
          stream: stream,
          api_base: @api_base || @provider.api_base,
          timeout: @config.request_timeout,
          connect_timeout: @config.connect_timeout,
          idle_timeout: stream ? @config.stream_idle_timeout : nil,
          proxy: @config.http_proxy,
          ssl: @config.ssl.try { |ssl| Connection.ssl_snapshot(ssl) },
          logger: logger,
          log_bodies: log_bodies.nil? ? logger.level <= ::Log::Severity::Debug : log_bodies,
          log_regexp_timeout: @config.log_regexp_timeout,
          max_retries: @config.max_retries,
          retry_interval: @config.retry_interval,
          retry_max_interval: @config.retry_max_interval,
          retry_interval_randomness: @config.retry_interval_randomness,
          retry_backoff_factor: @config.retry_backoff_factor,
        )
      end

      # Credentials, the signer, and the provider that parses errors travel
      # with each request, because the client is shared across contexts.
      # A subclass may override it to adjust every request it sends.
      protected def prepare(request : Request) : Nil
        @headers.each { |name, value| request.headers[name] = value }
        @provider.headers.each { |name, value| request.headers[name] = value }
        request.options.provider = @provider
        if signer = @signer
          request.options.signer = signer
        end
      end

      # The configuration's request headers go under the caller's, which
      # include the provider's own and `Chat#with_headers`.
      private def apply_request_headers(request : Request) : Nil
        @config.request_headers.each do |name, value|
          request.headers[name] = value unless request.headers.has_key?(name)
        end
      end

      private def self.setup_logging(app : Middleware, settings : Settings) : Middleware
        filters = [
          {/[A-Za-z0-9+\/=]{100,}/, "[BASE64 DATA]"},
          {/[-\d.e,\s]{100,}/, "[EMBEDDINGS ARRAY]"},
        ] of LogFormatter::Filter
        Logger.new(app, LogFormatter.new(settings.logger, bodies: settings.log_bodies, errors: true,
          filters: filters))
      end

      private def self.setup_retry(app : Middleware, settings : Settings) : Middleware
        Retry.new(app,
          max: settings.max_retries,
          interval: settings.retry_interval,
          max_interval: settings.retry_max_interval.to_f64,
          interval_randomness: settings.retry_interval_randomness,
          backoff_factor: settings.retry_backoff_factor.to_f64,
          retry_if: ->(env : Env, exception : Exception) { retry_if(env, exception) })
      end

      # Whether a failed request is sent again: one whose method is
      # idempotent on its own, or a POST that `retry_post?` clears.
      #
      # :nodoc:
      def self.retry_if(env : Env, exception : Exception?) : Bool
        cancellation_checkpoint(env)
        Retry::IDEMPOTENT_METHODS.includes?(env.method) || retry_post?(env, exception)
      end

      private def self.cancellation_checkpoint(env : Env) : Nil
        Support::Cancellation.check
      rescue error : CancelledError
        ReleaseRequest.release(env)
        raise error
      end

      private def self.retry_post?(env : Env, exception : Exception?) : Bool
        env.method == "post" && idempotent?(env) && !stream_delivered?(env) &&
          !fall_back_instead?(env, exception)
      end

      private def self.stream_delivered?(env : Env) : Bool
        env.request.stream_progress.try(&.started?) || false
      end

      private def self.idempotent?(env : Env) : Bool
        env.request.idempotent?
      end

      # Whether a fallback set up by `with_fallback_ready` takes this
      # failure instead of a retry on the same model.
      private def self.fall_back_instead?(env : Env, exception : Exception?) : Bool
        ready = FALLBACK.get
        return false unless ready && exception

        error = exception.is_a?(Error) ? exception : ConnectionError.new(exception.message)
        return false unless ready.call(error)

        error.is_a?(ConnectionError) || retry_wait(env, error) > FALLBACK_WAIT
      end

      # The wait in seconds the response's retry hints ask for, read as the
      # retry middleware reads them, or 0 without one.
      private def self.retry_wait(env : Env, error : Error) : Float64
        headers = env.response_headers || error.response.try(&.response_headers)
        return 0.0 unless headers

        {Retry::RETRY_AFTER, Retry::RATE_LIMIT_RESET}.compact_map { |name| header_seconds(headers[name]?) }.max? || 0.0
      end

      private def self.header_seconds(value : String?) : Float64?
        text = value.to_s.strip
        text.to_f64? || HTTP.parse_time(text).try { |time| (time - Time.utc).total_seconds }
      end

      private def inspect_attributes
        {provider: @provider.slug}
      end
    end
  end
end
