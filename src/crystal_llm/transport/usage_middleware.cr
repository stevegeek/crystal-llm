# ported from lib/ruby_llm/transport/usage_middleware.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Transport
    # Sits inside the retry middleware so every transport attempt produces
    # one usage observation.
    #
    # Divergence: ruby_llm finds the tracker in the request context under
    # `CONTEXT_KEY`; here it is `Request::Options#usage_tracker`.
    #
    # :nodoc:
    class UsageMiddleware < Middleware
      def initialize(@app : Middleware)
      end

      def call(env : Env) : Response
        tracker = env.request.usage_tracker
        return @app.call(env) unless tracker

        entry = tracker.start
        begin
          @app.call(env)
        rescue error
          tracker.fail_attempt(entry, error)
          raise error
        end
      end
    end
  end
end
