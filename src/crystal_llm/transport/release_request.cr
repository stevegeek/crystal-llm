# ported from lib/ruby_llm/transport/release_request.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Transport
    # Sits outside everything on a connection without retries, so an error
    # leaves it without the credentials of the request it answers.
    #
    # :nodoc:
    class ReleaseRequest < Middleware
      # The response outlives the call as `Message#raw`, `Error#response`,
      # and other results, which applications log and report. The request
      # holds the API key in its headers, the whole serialized conversation
      # in its body, and the provider and signer in its options, and a
      # streaming callback closes over the payload it was built from.
      def self.release(response : Response) : Response
        release(response.env)
        response
      end

      def self.release(env : Env) : Env
        env.request_body = nil
        env.request_headers = HTTP::Headers.new
        env.request.release
        env
      end

      def self.release(response : Nil) : Nil
        nil
      end

      def initialize(@app : Middleware)
      end

      def call(env : Env) : Response
        @app.call(env)
      rescue error : Error
        ReleaseRequest.release(error.response)
        raise error
      rescue error : HTTPError
        ReleaseRequest.release(error.response)
        raise error
      end
    end
  end
end
