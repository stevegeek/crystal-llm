# ported from lib/ruby_llm/mcp/collection.rb @ ruby_llm 2.2.3
module CrystalLLM
  class MCP
    # The MCP servers connected to a chat, readable by name.
    #
    #     chat.with_mcp(Linear.new(user: current_user))
    #     chat.mcp.linear        # => #<Linear ...>
    #     chat.mcp["linear"]     # => #<Linear ...>
    #     chat.mcp.map(&.name)   # => ["linear"]
    #
    # Divergence: a name the collection does not hold, read as a method,
    # raises KeyError where ruby_llm raises NoMethodError.
    class Collection
      include Enumerable(MCP)

      # :nodoc:
      def initialize
        @servers = {} of String => MCP
        @built = ({} of MCP => Chat).compare_by_identity
      end

      # :nodoc:
      def dup : Collection
        copy = Collection.new
        copy.copy_from(@servers, @built)
        copy
      end

      # :nodoc:
      protected def copy_from(servers : Hash(String, MCP), built : Hash(MCP, Chat)) : Nil
        @servers = servers.dup
        @built = built.dup
      end

      # :nodoc:
      def connect(server : MCP.class | Definition, chat : Chat) : MCP
        built = server.new
        @built[built] = chat
        connect(built, chat)
      end

      # :ditto:
      def connect(server : MCP, chat : Chat) : MCP
        replaced = self[server.name]
        check_name(server, replaced) if replaced
        release(replaced, chat) unless replaced.nil? || replaced.same?(server)
        @servers[server.name] = server
      end

      # :nodoc:
      def disconnect(chat : Chat) : Nil
        each { |server| release(server, chat) }
      end

      # The tools of the servers that can be reached.
      #
      # :nodoc:
      def reachable_tools : Array(CrystalLLM::Tool)
        flat_map { |server| Outages.tools(server) }
      end

      # The names of the servers that can't be reached.
      #
      # :nodoc:
      def unreachable : Array(String)
        reachable_tools
        self.select { |server| Outages.down?(server) }.map(&.name)
      end

      # Returns the server named *name*, or nil.
      def [](name : String | Symbol) : MCP?
        @servers[name.to_s]?
      end

      # Yields each server.
      def each(& : MCP ->) : Nil
        @servers.each_value { |server| yield server }
      end

      # Returns whether no servers are connected.
      def empty? : Bool
        @servers.empty?
      end

      # :nodoc:
      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << " " << @servers.keys.join(", ") << ">"
      end

      private def check_name(server : MCP, connected : MCP) : Nil
        return unless server.settings.derived_name? && connected.settings.derived_name?
        return if server.settings.endpoint == connected.settings.endpoint

        raise ArgumentError.new("MCP servers #{connected.settings.endpoint} and #{server.settings.endpoint} are both " \
                                "named #{server.name.inspect}. Pass name: to CrystalLLM.mcp to tell them apart")
      end

      private def release(server : MCP, chat : Chat) : Nil
        builder = @built[server]?
        if builder && builder.same?(chat)
          @built.delete(server)
          server.close
        end
      end

      # The server of a name, read as a method: `chat.mcp.linear`.
      macro method_missing(call)
        {% if call.args.empty? && !call.block && (call.named_args.nil? || call.named_args.empty?) %}
          self[{{ call.name.stringify }}] || raise KeyError.new("No MCP server named {{ call.name.id }} is connected")
        {% else %}
          {% raise "undefined method '#{call.name}' for CrystalLLM::MCP::Collection" %}
        {% end %}
      end
    end
  end
end
