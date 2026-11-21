# ported from lib/ruby_llm/file_store/tools.rb @ ruby_llm 2.2.3
module CrystalLLM
  class FileStore
    # The tools `Chat#with_file_store` gives the model, by the names its
    # `tools:` option takes: "read" for `list_files`, `read_file`, and
    # `search_files`, "write" for `write_file`, "edit" for `edit_file`, and
    # "delete" for `delete_file`. Names are Strings (ruby_llm's Symbols);
    # `tools:` takes Symbols or Strings.
    #
    # :nodoc:
    module Tools
      DEFAULT = %w[read write edit]

      # Returns the tool classes of each group, in order.
      def self.groups : Hash(String, Array(Base.class))
        {
          "read"   => [List, Read, Search] of Base.class,
          "write"  => [Write] of Base.class,
          "edit"   => [Edit] of Base.class,
          "delete" => [Delete] of Base.class,
        }
      end

      # Returns *tools*, a name or an Array of them, as Strings in the order
      # of `groups`. Raises ArgumentError for a name it does not know, and
      # without "read".
      def self.names(tools : String | Symbol) : Array(String)
        names([tools.to_s])
      end

      # :ditto:
      def self.names(tools : Array | Tuple) : Array(String)
        names = tools.to_a.map(&.to_s)
        known = groups.keys
        unknown = names - known
        unless unknown.empty?
          raise ArgumentError.new(
            "tools: takes :read, :write, :edit, and :delete, got #{unknown.map { |name| ":#{name}" }.join(", ")}"
          )
        end
        unless names.includes?("read")
          raise ArgumentError.new("tools: needs :read, since the model reads its files with it")
        end

        known & names
      end

      # Returns the tool classes for *names*.
      def self.classes(names : Array(String)) : Array(Base.class)
        names.flat_map { |name| groups[name] }
      end
    end
  end
end

require "./tools/base"
require "./tools/list"
require "./tools/read"
require "./tools/search"
require "./tools/write"
require "./tools/edit"
require "./tools/delete"
