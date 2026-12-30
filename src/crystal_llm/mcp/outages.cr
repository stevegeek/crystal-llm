# ported from lib/ruby_llm/mcp/outages.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "http/common"
require "json"
require "./error"
require "./stdio"

module CrystalLLM
  class MCP
    # The servers that could not be reached lately, for this whole process. A
    # server waits this long, or as long as its Retry-After asks, before
    # anyone tries it again, since a server that never answers would
    # otherwise hold up every request, and each request in a job builds its
    # MCP objects anew. A server that answers that it is unavailable, with
    # HTTP 429 or a 5xx status, counts as one that can't be reached; one that
    # refuses the credentials or the request does not, since trying again
    # won't fix that. A 429 counts only against the credentials that got it.
    #
    # :nodoc:
    module Outages
      BACKOFF           = 60.0
      CREDENTIAL_HEADER = /key|token|secret|auth|cookie|credential/i
      PARTLY_RUN        = "The call may have partly run, so check before trying it again."

      # The tool error of a call the server failed, which a chat gives the
      # model like any tool error. ruby_llm's is a Hash subclass; here it
      # holds the error's text, and `to_h` is the Hash.
      class Failure
        getter error : String

        def initialize(@error : String)
        end

        def to_h : Hash(String, JSON::Any)
          {"error" => JSON::Any.new(error)}
        end
      end

      @@lock = Mutex.new
      @@retry_at = {} of String => Time::Instant

      def self.tools(server : MCP) : Array(CrystalLLM::Tool)
        return [] of CrystalLLM::Tool if down?(server)

        server.tools
      rescue error : CrystalLLM::Error
        raise error unless unavailable?(error)

        report(server, error) if record(server, error)
        [] of CrystalLLM::Tool
      end

      # Yields to call one of *server*'s tools, and returns the tool error
      # when the server fails the call, or right away while the server sits
      # out. A handler declared on the server's class or on MCP::Tool takes
      # the error instead, but not one every Tool inherits, so a catch-all on
      # CrystalLLM::Tool keeps the outage handling. Checking on a task still
      # raises, since the task may still be running. A task that already raised
      # its failure returns the tool error.
      def self.calling(server : MCP, tool : MCP::Tool, input : Hash(String, JSON::Any)?, & : -> T) : T | Failure forall T
        if input && input.has_key?("task")
          return ended_task(server, tool, input) || yield
        end
        return Failure.new("The #{server.name} MCP server can't be reached right now") if down?(server)

        begin
          yield
        rescue error : CancelledError
          raise error
        rescue error : Exception
          raise error if rescued?(server, tool, error)

          failed_call(server, tool, error) || raise error
        end
      end

      # Returns the tool error for a call *server* failed, or nil for an error
      # the call should raise: one that is not the server's, or a refusal such
      # as missing credentials or an unknown endpoint. A server that is
      # unavailable sits out until its backoff ends. The model reads what the
      # server wrote, even with redacted error messages, since it is the one
      # deciding what to do next.
      def self.failed_call(server : MCP, tool : MCP::Tool, error : Exception) : Failure?
        return unless error.is_a?(CrystalLLM::Error)
        return unless error.is_a?(MCP::Error) || unavailable?(error)
        return if refused_status?(error.response.try(&.status))

        if unavailable?(error)
          report(server, error) if record(server, error)
          server.forget_tools
        end
        Failure.new(failure_text(server, tool, error))
      end

      def self.down?(server : MCP) : Bool
        return false if server.tools_listed? || @@lock.synchronize { prune.empty? }

        retrying?(key(server)) || retrying?(limited_key(server))
      end

      def self.clear : Nil
        @@lock.synchronize { @@retry_at.clear }
      end

      # The tool error of a task that ended without a result, or nil while its
      # state says it may still run.
      private def self.ended_task(server : MCP, tool : MCP::Tool, input : Hash(String, JSON::Any)) : Failure?
        status = Support::JSONValue.string?(Support::JSONValue.dig?(input, "task", "status"))
        return unless status == "failed" || status == "cancelled"

        error = Task.load(server, input).error
        raise error if rescued?(server, tool, error)

        Failure.new(failure_text(server, tool, error))
      end

      private def self.rescued?(server : MCP, tool : MCP::Tool, error : Exception) : Bool
        !(server.rescue_handler_for(error) || tool.class.rescue_handler_for(error, within: MCP::Tool)).nil?
      end

      # Names the error by its class and status, never its message, since a
      # connection error's message can carry the server's host or URL.
      private def self.report(server : MCP, error : CrystalLLM::Error) : Nil
        status = error.response.try(&.status)
        detail = [error.class.name, status ? "HTTP #{status}" : nil].compact.join(", ")
        CrystalLLM.logger.warn { "MCP server #{server.name} is unreachable, so its tools sit out: #{detail}" }
        payload = Support::Instrumentation::Payload.new
        payload["server"] = server.name
        payload["error"] = error.class.name
        payload["status"] = status.to_i64 if status
        CrystalLLM.instrument("mcp_unreachable.crystal_llm", payload, config: server.config)
      end

      # What the server wrote, or the error's own message when it wrote
      # nothing, as an empty message would tell the model nothing.
      private def self.failure_text(server : MCP, tool : MCP::Tool, error : CrystalLLM::Error) : String
        detail = [error.provider_message, error.message].find { |candidate| !candidate.to_s.strip.empty? }
        text = "The #{server.name} MCP server failed: #{detail}"
        partly_run?(tool, error) ? "#{text.rchop('.')}. #{PARTLY_RUN}" : text
      end

      # A call that broke off, or that the server failed with a 5xx status,
      # may have done some of its work before it stopped, unless the tool says
      # it has no effect or the same call again has none.
      private def self.partly_run?(tool : MCP::Tool, error : CrystalLLM::Error) : Bool
        return false if tool.read_only? || (tool.idempotent? && !tool.destructive?)

        unavailable?(error) && error.response.try(&.status) != 429
      end

      private def self.unavailable?(error : CrystalLLM::Error) : Bool
        case error
        when ConnectionError, RateLimitError, ServerError, ServiceUnavailableError, OverloadedError, Stdio::Unavailable
          true
        else
          unavailable_status?(error.response.try(&.status))
        end
      end

      private def self.refused_status?(status : Int32?) : Bool
        !status.nil? && (400..499).includes?(status) && !unavailable_status?(status)
      end

      private def self.unavailable_status?(status : Int32?) : Bool
        !status.nil? && (status == 429 || (500..599).includes?(status))
      end

      private def self.backoff(error : CrystalLLM::Error) : Float64
        value = error.response.try(&.headers["Retry-After"]?).to_s
        seconds = value.to_f? || seconds_until(value)
        seconds && seconds > 0 ? seconds : BACKOFF
      end

      private def self.seconds_until(date : String) : Float64?
        time = ::HTTP.parse_time(date) || return
        (time - Time.utc).total_seconds
      end

      # Returns whether this caller started the backoff.
      private def self.record(server : MCP, error : CrystalLLM::Error) : Bool
        key = backoff_key(server, error) || return false
        @@lock.synchronize do
          next false if prune.has_key?(key)

          @@retry_at[key] = Time.instant + backoff(error).seconds
          true
        end
      end

      # A 429 whose credentials can't be resolved starts no backoff, since the
      # server-wide key would sit the server out for every tenant.
      private def self.backoff_key(server : MCP, error : CrystalLLM::Error) : String?
        return key(server) unless error.response.try(&.status) == 429

        begin
          limited_key(server)
        rescue Exception
          nil
        end
      end

      private def self.retrying?(key : String) : Bool
        @@lock.synchronize do
          retry_at = @@retry_at[key]?
          !retry_at.nil? && retry_at > Time.instant
        end
      end

      private def self.prune : Hash(String, Time::Instant)
        now = Time.instant
        @@retry_at.reject! { |_, retry_at| retry_at <= now }
      end

      # Settings, not classes, since `CrystalLLM.mcp` builds its settings per
      # call. Settings that depend on runtime state can differ per object, and
      # so can the connection settings of an object's context, so one
      # tenant's server never sidelines another's.
      private def self.key(server : MCP) : String
        settings = server.settings
        path = settings.env.find { |name, _| name == "PATH" }.try(&.last)
        local = [settings.directory, path].compact
        return "object:#{server.object_id}" unless settings.endpoint_literal? && local.all?(&.literal?)
        return "object:#{server.object_id}" if settings.command && !settings.env.values.all?(&.literal?)

        config = server.config
        # `SSLOptions#inspect` is redacted and the same for every value, so the
        # key uses its value hash: two contexts with different TLS settings
        # keep separate outage records, as upstream's snapshot does.
        ssl = config.ssl.try { |options| CrystalLLM::Transport::Connection.ssl_snapshot(options).hash.to_s }
        parts = [settings.literal_url] + settings.literal_command +
                [directory(settings), path ? path.literal : ENV["PATH"]?, config.http_proxy, ssl, config.request_timeout.to_s]
        parts.to_json
      end

      private def self.directory(settings : Settings) : String?
        value = settings.directory.try(&.literal) || (Dir.current if settings.command)
        value.try { |directory| Path[directory].absolute? ? directory : File.join(Dir.current, directory) }
      end

      # Hashes only the credentials, so secrets are not kept for the backoff
      # and a per-request header such as X-Request-Id keeps the same key.
      private def self.limited_key(server : MCP) : String
        {key(server), Digest::SHA256.hexdigest(credentials(server).to_json)}.to_json
      end

      private def self.credentials(server : MCP) : {Array({String, String}), Array(String?)}
        settings = server.settings
        headers = settings.headers.compact_map do |name, value|
          {name.downcase, value.resolve(server)} if name.matches?(CREDENTIAL_HEADER)
        end
        identity = if settings.oauth
                     server.oauth_client.identity
                   else
                     [settings.bearer_token.try(&.resolve(server))] of String?
                   end
        {headers.sort, identity}
      end
    end
  end
end
