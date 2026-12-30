# ported from lib/ruby_llm/mcp/oauth/memory_store.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class MCP
    class OAuth
      # Where OAuth credentials live: `Configuration#mcp_credential_store`.
      # ruby_llm duck-types the store; here it is this base class. A store
      # keeps Hashes with String keys under String keys. `owner` names whose
      # credentials they are, as `MCP.oauth`'s *owner:* resolved to a String
      # (`to_gid` when it has one, `to_s` otherwise), or nil for what belongs
      # to no one, such as a client registration. Override `synchronize` to
      # lock a key across processes while CrystalLLM refreshes it.
      abstract class CredentialStore
        abstract def read(key : String) : Hash(String, JSON::Any)?

        abstract def write(key : String, data : Hash(String, JSON::Any), *, owner : String? = nil) : Nil

        abstract def delete(key : String) : Nil

        def synchronize(key : String, & : -> T) : T forall T
          yield
        end
      end

      # Keeps OAuth credentials in memory for the life of the process.
      # Applications with a database keep them there instead.
      #
      # :nodoc:
      class MemoryStore < CredentialStore
        def initialize
          @credentials = {} of String => Hash(String, JSON::Any)
          @lock = Mutex.new
        end

        def read(key : String) : Hash(String, JSON::Any)?
          @lock.synchronize { @credentials[key]? }
        end

        def write(key : String, data : Hash(String, JSON::Any), *, owner : String? = nil) : Nil
          @lock.synchronize { @credentials[key] = data }
          nil
        end

        def delete(key : String) : Nil
          @lock.synchronize { @credentials.delete(key) }
          nil
        end
      end
    end
  end
end
