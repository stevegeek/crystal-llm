# ported from lib/ruby_llm/support/process_cache.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Support
    # A small process-wide cache that evicts its least recently used entry.
    #
    # Divergence: Crystal hashes are typed, so the cache is generic over its
    # key and value types: `ProcessCache(String, Client).new`.
    #
    # :nodoc:
    class ProcessCache(K, V)
      LIMIT = 64

      def initialize(*, @limit : Int32 = LIMIT)
        @lock = Mutex.new
        @pid = Process.pid
        @entries = {} of K => V
      end

      # Builds outside the lock, so a slow build never stalls other fibers.
      # When two callers race, the first value stored wins.
      def fetch(key : K, & : -> V) : V
        cached = @lock.synchronize { touch(key) }
        return cached unless cached.nil?

        store(key, yield)
      end

      def has_key?(key : K) : Bool
        @lock.synchronize do
          forget_inherited_entries
          @entries.has_key?(key)
        end
      end

      def clear : Nil
        @lock.synchronize { @entries.clear }
      end

      def delete(key : K) : V?
        @lock.synchronize do
          forget_inherited_entries
          @entries.delete(key)
        end
      end

      private def touch(key : K) : V?
        forget_inherited_entries
        value = @entries.delete(key)
        @entries[key] = value unless value.nil?
        value
      end

      private def store(key : K, value : V) : V
        @lock.synchronize do
          existing = touch(key)
          value = existing unless existing.nil?
          @entries[key] = value
          while @entries.size > @limit
            @entries.shift
          end
          value
        end
      end

      # A forked child shares its parent's sockets and credentials. Closing
      # them here would tear down the parent's connections, so the child only
      # forgets them.
      private def forget_inherited_entries : Nil
        return if @pid == Process.pid

        @pid = Process.pid
        @entries = {} of K => V
      end
    end
  end
end
