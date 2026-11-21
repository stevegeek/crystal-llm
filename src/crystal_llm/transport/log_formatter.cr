# ported from lib/ruby_llm/transport/log_formatter.rb @ ruby_llm 2.2.3
require "log"
require "../support/fiber_local"

module CrystalLLM
  module Transport
    # Writes the debug lines of a connection: the request, the response, and
    # a failure, with long payloads shortened and credentials replaced.
    #
    # A request that succeeded and was billed must not fail because a debug
    # log filter gave up on a large body.
    #
    # The cached connection's formatter is shared by every context, so the
    # configuration whose credentials it filters is set in fiber-local
    # storage for the duration of each request. A `Connection.basic`
    # formatter serves one configuration and is given it directly.
    #
    # Divergences from ruby_llm:
    # - It subclasses `Faraday::Logging::Formatter` there. Here it also does
    #   that class's part: `request`, `response`, and `exception` write the
    #   lines, and the filters are given to the constructor.
    # - A body is logged as JSON text where Ruby logs an inspected Hash.
    # - Ruby stops a filter that runs longer than `log_regexp_timeout`.
    #   Crystal's regular expressions cannot be timed; the engine gives up
    #   on its own match limit instead, and that is what is caught.
    #
    # :nodoc:
    class LogFormatter
      CONFIG   = Support::FiberLocal(Configuration).new
      FILTERED = "[FILTERED]"

      # A pattern and what replaces its matches.
      alias Filter = {Regex, String}

      property config : Configuration? = nil

      def self.with_config(config : Configuration, &)
        CONFIG.with(config) { yield }
      end

      # Writes a debug line to *config*'s logger with its credentials
      # replaced. The block runs only when the logger is at debug level.
      def self.log_debug(config : Configuration, &message : -> String) : Nil
        (config.logger || CrystalLLM.logger).debug { redact(message.call, config.secret_values) }
      end

      # Longer secrets go first, so a key that contains another key is
      # replaced whole instead of leaving its remainder in the line.
      def self.redact(text : String, secrets : Array(String)) : String
        secrets.uniq.sort_by { |secret| -secret.size }
          .reduce(text) { |output, secret| secret.empty? ? output : output.gsub(secret, FILTERED) }
      end

      def initialize(@logger : ::Log, *, @bodies : Bool = false, @errors : Bool = true,
                     @filters : Array(Filter) = [] of Filter)
      end

      def request(env : Env) : Nil
        debug("request") { apply_filters("#{env.method.upcase} #{env.url}") }
        log_body("request", env.request_body) if @bodies
      end

      def response(env : Env) : Nil
        debug("response") { apply_filters("Status #{env.status}") }
        log_body("response", env.body) if @bodies
      end

      def exception(error : Exception) : Nil
        return unless @errors

        debug("error") { apply_filters(error.message.to_s) }
        return unless @bodies

        body = case error
               when Error     then error.response.try(&.body)
               when HTTPError then error.response.body
               end
        log_body("error", body) if body
      end

      # Credentials are replaced on the way out, whatever wrote the line.
      def debug(progname : String? = nil, & : -> String) : Nil
        config = @config || CONFIG.get
        @logger.debug do
          line = yield
          line = LogFormatter.redact(line, config.secret_values) if config
          progname ? "#{progname}: #{line}" : line
        end
      end

      private def log_body(type : String, body : Body) : Nil
        return if body.nil?
        return if body.is_a?(JSON::Any) && body.raw.nil?

        debug(type) { apply_filters(dump_body(body)) }
      end

      private def dump_body(body : Body) : String
        case body
        when String          then body.scrub
        when Bytes           then "[#{body.size} bytes]"
        when JSON::Any       then body.as_s?.try(&.scrub) || body.to_json
        when Multipart::Form then "[multipart form: #{body.keys.join(", ")}]"
        else                      ""
        end
      end

      private def apply_filters(output : String) : String
        @filters.reduce(output) { |text, (pattern, replacement)| text.gsub(pattern, replacement) }
      rescue Regex::Error
        "[NOT LOGGED: FILTER TIMED OUT]"
      end
    end
  end
end
