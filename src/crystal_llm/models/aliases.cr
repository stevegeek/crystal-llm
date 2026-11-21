# ported from lib/ruby_llm/models/aliases.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Models
    # Maps the short names models go by to each provider's own id for them.
    #
    # Divergence: ruby_llm reads aliases.json from the gem's directory at
    # runtime; here the file is compiled into the program, so a binary carries
    # its own alias map.
    #
    # :nodoc:
    class Aliases
      ALIASES_JSON = {{ read_file("#{__DIR__}/../aliases.json") }}

      @@aliases : Hash(String, Hash(String, String))? = nil
      @@load_lock = Mutex.new

      def self.resolve(model_id : String, provider : String | Symbol | Nil = nil) : String
        entry = aliases[model_id]?
        return model_id unless entry

        if provider
          entry[provider.to_s]? || model_id
        else
          entry.values.first? || model_id
        end
      end

      def self.aliases : Hash(String, Hash(String, String))
        @@aliases || @@load_lock.synchronize { @@aliases ||= load_aliases }
      end

      # The source file the compiled-in aliases were read from.
      def self.aliases_file : String
        {{ "#{__DIR__.id}/../aliases.json" }}
      end

      def self.load_aliases : Hash(String, Hash(String, String))
        Hash(String, Hash(String, String)).from_json(ALIASES_JSON)
      end

      def self.reload : Hash(String, Hash(String, String))
        @@aliases = load_aliases
      end
    end
  end
end
