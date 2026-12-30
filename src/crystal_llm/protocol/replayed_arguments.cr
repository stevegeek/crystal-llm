# ported from lib/ruby_llm/protocol/replayed_arguments.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Protocol
    # Replayed provider content keeps the argument text of calls that were
    # not a JSON object, and some providers reject such a request. These
    # helpers swap that text for empty arguments.
    #
    # :nodoc:
    module ReplayedArguments
      extend self

      def malformed_call_ids(message : Message) : Array(String)
        message.tool_calls.compact_map { |call| call.provider_call_id if call.malformed_arguments? }
      end

      # Returns *entries* with the *arguments* field of every entry whose
      # *id* field (or one of several) names a malformed call of *message*
      # replaced by *empty*. Anything that is not an array comes back as it
      # is.
      def blank(entries : JSON::Any, message : Message, *, id : String | Array(String), arguments : String,
                empty : JSON::Any) : JSON::Any
        list = entries.as_a?
        return entries unless list

        ids = malformed_call_ids(message)
        return entries if ids.empty?

        JSON::Any.new(blank_entries(list, ids, id, arguments, empty))
      end

      # :ditto:
      def blank(entries : Array(JSON::Any), message : Message, *, id : String | Array(String), arguments : String,
                empty : JSON::Any) : Array(JSON::Any)
        ids = malformed_call_ids(message)
        return entries if ids.empty?

        blank_entries(entries, ids, id, arguments, empty)
      end

      # :ditto:
      def blank(entries : Nil, message : Message, *, id : String | Array(String), arguments : String,
                empty : JSON::Any) : Nil
        nil
      end

      private def blank_entries(entries : Array(JSON::Any), ids : Array(String), id : String | Array(String),
                                arguments : String, empty : JSON::Any) : Array(JSON::Any)
        keys = id.is_a?(Array) ? id : [id]
        entries.map do |entry|
          fields = entry.as_h?
          next entry unless fields && fields.has_key?(arguments)
          next entry unless keys.any? { |key| fields[key]?.try(&.as_s?).try { |value| ids.includes?(value) } }

          JSON::Any.new(fields.merge({arguments => empty}))
        end
      end
    end
  end
end
