# ported from lib/ruby_llm/transport/json_response.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Transport
    # Parses the body of a JSON response. An empty body becomes JSON null,
    # and a body that is not valid JSON raises an Error that carries the
    # response.
    #
    # Divergences from ruby_llm:
    # - There are no `parser_options`: parsed JSON is always a `JSON::Any`
    #   with String keys.
    # - `RAW_KEY` is `Request::Options#raw_body?`.
    #
    # :nodoc:
    class JsonResponse < Middleware
      def initialize(@app : Middleware, *, @preserve_raw : Bool = false)
      end

      def call(env : Env) : Response
        response = @app.call(env)
        on_complete(env)
        response
      end

      # Parses the body of the completed response in *env*, as Faraday's
      # `on_complete` hook does upstream.
      def on_complete(env : Env) : Nil
        body = env.body.as_s?
        return unless body && json_response?(env) && !env.request.raw_body?

        env.raw_body = body if @preserve_raw
        env.body = body.strip.empty? ? JSON::Any.new(nil) : parse(body)
      rescue error : JSON::ParseException | ArgumentError
        raise Error.new("The response body is not valid JSON", response: env.response, cause: error)
      end

      private def parse(body : String) : JSON::Any
        raise ArgumentError.new("The response body is not valid UTF-8") unless body.valid_encoding?

        JSON.parse(body)
      end

      private def json_response?(env : Env) : Bool
        content_type = env.response_headers.try(&.["Content-Type"]?).to_s.split(';', 2).first.strip
        content_type.matches?(/\bjson$/)
      end
    end
  end
end
