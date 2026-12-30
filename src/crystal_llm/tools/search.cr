# ported from lib/ruby_llm/tools/search.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Tools
    # The `tool_search` tool a chat with deferred tools gives the model when
    # its provider has no tool search of its own. The model searches the
    # deferred tools by what it needs to do, or names them, and the chat
    # sends the definitions of the tools it found with every request after
    # that. See `Chat#deferred_tools`.
    #
    # :nodoc:
    class Search < Tool
      DEFAULT_LIMIT  =  5
      MAX_LIMIT      = 20
      SELECT         = "select:"
      SUMMARY_LENGTH = 200

      inline_limit false

      def self.tool_name : String
        "tool_search"
      end

      def self.loaded_names(content : String?) : Array(String)
        text = content.to_s
        return [] of String unless text.starts_with?('{')

        names = JSON.parse(text)["loaded"]?.try(&.as_a?)
        names ? names.map { |name| name.as_s? || name.raw.to_s } : [] of String
      rescue JSON::ParseException
        [] of String
      end

      # *tools* returns the deferred tools by name, each time it is asked.
      def initialize(@tools : Proc(Hash(String, Tool)))
      end

      def description : String?
        "Loads tools you can call in this conversation but whose definitions are not shown yet. Search by what " \
        "you need to do, in a few words, and the tools that match become callable from your next step on, for " \
        "the rest of the conversation. Pass #{SELECT}name,other_name to load tools by name. " \
        "Tools you can load: #{@tools.call.keys.join(", ")}."
      end

      def parameters_schema : Hash(String, JSON::Any)?
        Support::JSONValue.object(
          type: "object",
          properties: {
            query: {type: "string",
                    description: "A few words about the task, or #{SELECT} and tool names, comma-separated"},
            limit: {type: "integer",
                    description: "How many matching tools to load, #{MAX_LIMIT} at most. " \
                                 "#{SELECT} loads every tool it names",
                    default: DEFAULT_LIMIT, minimum: 1, maximum: MAX_LIMIT},
          },
          required: %w[query],
          additionalProperties: false,
        )
      end

      # The arguments stay as the model sent them: ruby_llm reads the query
      # with `to_s` and the limit with `to_i`, whatever their types.
      def execute(query : JSON::Any, limit : JSON::Any = JSON::Any.new(DEFAULT_LIMIT.to_i64))
        tools = @tools.call
        text = query.as_s? || query.raw.to_s
        found = matches(tools, text, (Support::JSONValue.integer?(limit) || 0_i64).clamp(1, MAX_LIMIT).to_i32)
        result = found.empty? ? nothing_found(tools, text) : loaded(found)
        missing = text.starts_with?(SELECT) ? requested(text) - Support::JSONValue.strings(result["loaded"]?) : [] of String
        result["not_loaded"] = Support::JSONValue.from(missing) unless missing.empty?
        result
      end

      private def nothing_found(tools : Hash(String, Tool), query : String) : Hash(String, JSON::Any)
        Support::JSONValue.object(loaded: [] of String,
          error: "No tools match #{query}. Tools you can load: #{tools.keys.join(", ")}")
      end

      private def loaded(found : Array({String, Tool})) : Hash(String, JSON::Any)
        Support::JSONValue.object(loaded: found.map(&.first),
          tools: found.map { |name, tool| {name: name, description: summary(tool)} })
      end

      private def matches(tools : Hash(String, Tool), query : String, limit : Int32) : Array({String, Tool})
        return selected(tools, requested(query)) if query.starts_with?(SELECT)

        terms = words(query)
        ranked = [] of {Int32, Int32, String}
        tools.each_with_index do |(name, tool), index|
          score = terms.sum { |term| score(name, tool, term) }
          ranked << {-score, index, name} if score > 0
        end
        ranked.sort.first(limit).map { |_, _, name| {name, tools[name]} }
      end

      private def requested(query : String) : Array(String)
        query.lchop(SELECT).split(',').map(&.strip).reject(&.empty?).uniq
      end

      private def selected(tools : Hash(String, Tool), names : Array(String)) : Array({String, Tool})
        names.compact_map { |name| tools[name]?.try { |tool| {name, tool} } }
      end

      private def score(name : String, tool : Tool, term : String) : Int32
        return 4 if words(name).includes?(term)
        return 2 if name.downcase.includes?(term)
        return 1 if words("#{tool.description} #{parameter_names(tool)}").any?(&.starts_with?(term))

        0
      end

      private def words(text : String) : Array(String)
        text.downcase.scan(/[[:alnum:]]+/).map(&.[0])
      end

      private def parameter_names(tool : Tool) : String
        properties = tool.parameters_schema.try(&.["properties"]?).try(&.as_h?)
        properties ? properties.keys.join(" ") : ""
      end

      private def summary(tool : Tool) : String
        text = tool.description.to_s.strip
        text.size > SUMMARY_LENGTH ? "#{text[0, SUMMARY_LENGTH - 3].rstrip}..." : text
      end
    end
  end
end
