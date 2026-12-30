# ported from lib/ruby_llm/mcp/oauth/grant.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"

module CrystalLLM
  class MCP
    class OAuth
      # Compares snapshots from the credential store. A refresh can change the
      # access token without changing the sign-in that owns a session.
      #
      # :nodoc:
      module Grant
        extend self

        REFRESH_EARLY = 60

        # Older callback writers can keep fields they don't recognize while
        # replacing the tokens. Trust the stored ID only for the tokens that
        # were saved with it. For older credentials the first refresh carries
        # forward the fingerprint, so concurrent refreshes still converge.
        def id(data : Data) : String
          current = fingerprint(data)
          return current unless Support::JSONValue.string?(data["grant_fingerprint"]?) == current

          Support::JSONValue.string?(data["grant_id"]?) || current
        end

        def fingerprint(data : Data) : String
          fields = %w[issuer client_id access_token refresh_token].map { |name| data[name]? }
          Digest::SHA256.hexdigest(fields.to_json)
        end

        # Seconds since the epoch, the clock credentials expire by.
        def now : Int64
          Time.utc.to_unix
        end

        def unexpired?(data : Data) : Bool
          expires_at = Support::JSONValue.integer?(data["expires_at"]?)
          expires_at.nil? || expires_at > now
        end

        def expiring?(data : Data) : Bool
          expires_at = Support::JSONValue.integer?(data["expires_at"]?)
          !expires_at.nil? && expires_at - REFRESH_EARLY < now
        end

        def token_id(data : Data) : {String, String}
          {id(data), Digest::SHA256.hexdigest(data["access_token"]?.try(&.raw).to_s)}
        end

        # A late 401 must invalidate its own token without reviving any other
        # handle. Record only fingerprints. This lock is independent from the
        # store so a rejection takes effect even during a refresh.
        class Rejections
          def initialize
            @tokens = Set({String, String}).new
            @lock = Mutex.new
          end

          def record(data : Data) : {String, String}
            token = Grant.token_id(data)
            @lock.synchronize { @tokens.add(token) }
            token
          end

          def check(data : Data) : Data
            return data unless data.has_key?("access_token")

            rejected = @lock.synchronize { !@tokens.empty? && @tokens.includes?(Grant.token_id(data)) }
            rejected ? data.merge({"expires_at" => JSON::Any.new(0_i64)}) : data
          end

          def check(data : Nil) : Nil
          end
        end

        def rejected?(challenge : Challenge?) : Bool
          return false unless challenge

          %w[bearer dpop].any? { |scheme| challenge[scheme]?.try(&.["error"]?) == "invalid_token" }
        end
      end
    end
  end
end
