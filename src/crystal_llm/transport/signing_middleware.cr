# ported from lib/ruby_llm/transport/signing_middleware.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Transport
    # Sits inside the retry middleware so every transport attempt is signed
    # when it is sent, over the body it sends. A signature computed once
    # before the first attempt can expire before a retry goes out.
    #
    # The signer is a `Transport::Signer`: it receives the `Env`, whose
    # `method`, `url`, `request_headers`, and `request_body_text` describe
    # the attempt, and returns the headers to set.
    #
    # Divergence: ruby_llm finds the signer in the request context under
    # `CONTEXT_KEY`; here it is `Request::Options#signer`.
    #
    # :nodoc:
    class SigningMiddleware < Middleware
      def initialize(@app : Middleware)
      end

      def call(env : Env) : Response
        if signer = env.request.signer
          sign(env.request_headers, signer.call(env))
        end
        @app.call(env)
      end

      # A nil value removes a header an earlier attempt was signed with.
      private def sign(headers : HTTP::Headers, signed : Hash(String, String?)) : Nil
        signed.each do |name, value|
          if value.nil?
            headers.delete(name)
          else
            headers[name] = value
          end
        end
      end
    end
  end
end
