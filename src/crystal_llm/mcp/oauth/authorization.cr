# ported from lib/ruby_llm/mcp/oauth/authorization.rb @ ruby_llm 2.3.0
require "json"
require "./proofs"

module CrystalLLM
  class MCP
    class OAuth
      # One RPC, including nonce challenges and stream reconnects. A proof is
      # signed for each send. Only a refresh of the grant we actually sent can
      # replace it, even when that send was anonymous.
      #
      # :nodoc:
      class Authorization
        getter grant_id : String?

        @connected : Proc(Bool)
        @grant : Data?

        def initialize(@oauth : OAuth, @grant : Data?, @url : String, @proofs : Proofs, @grant_id : String?,
                       &connected : -> Bool)
          @connected = connected
        end

        def current? : Bool
          @connected.call && @oauth.sign_in_id == @grant_id
        end

        def headers(verb : String, *, cleanup : Bool = false) : Hash(String, String)
          raise UnauthorizedError.new("MCP connection was disconnected") unless @connected.call

          sent = @grant
          return {} of String => String unless sent && sent.has_key?("access_token")

          # A known grant that cannot be renewed must not silently become an
          # anonymous request or use a configured Authorization header.
          current = @oauth.for_request(sent, cleanup: cleanup) || raise UnauthorizedError.new("MCP authorization expired")
          @grant = current
          token = Support::JSONValue.string?(current["access_token"]?).to_s
          unless Support::JSONValue.string?(current["token_type"]?) == "DPoP"
            return {"Authorization" => "Bearer #{token}"}
          end

          proof = @proofs.sign(current["dpop_key"].as_s, @url, token: token, verb: verb)
          {"Authorization" => "DPoP #{token}", "DPoP" => proof}
        end

        def recover(challenge : Challenge, *, nonce : String?, recovered : Array(String)) : String?
          return unless @connected.call

          @oauth.recover(challenge, nonce: nonce, recovered: recovered, used: @grant,
            on_grant: ->(updated : Data) { @grant = updated; nil })
        end
      end
    end
  end
end
