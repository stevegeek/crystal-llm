# ported from lib/ruby_llm/request_shape/part.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class RequestShape
    # A Part describes one piece of a turn by its kind and size, never by its
    # content.
    #
    #     part.kind    # => "tool_call"
    #     part.name    # => "find_tasks"
    #     part.size    # => 42
    #     part.unit    # => "chars"
    #     part.signed? # => true
    #     part.to_s    # => "call find_tasks (args 42 chars), signed"
    #
    # :nodoc:
    class Part
      include Support::Inspectable

      private TEXT_KINDS = %w[text thinking]

      # The kind of piece: "text", "thinking", "image", "audio", "video",
      # "document", "tool_call", "tool_result", or "other" for a piece
      # CrystalLLM does not classify, such as a provider tool step.
      getter kind : String

      # The size of the piece as the request sends it, in `unit`: the
      # characters of text, thinking, tool call arguments, and a tool
      # result's text, or of its JSON when it is structured data, and the
      # bytes of inline media. Media inside a tool result follows it as parts
      # of its own. Returns nil when there is nothing to measure, such as
      # media sent by URL or thinking the provider encrypted.
      getter size : Int64?

      # The unit of `size`: "chars" or "bytes", or nil without a size.
      getter unit : String?

      # The tool's name for a tool call, and for a tool result the name of
      # the call it answers, which is nil when no call in the request matches
      # it. For an "other" piece, the provider's name for it.
      getter name : String?

      # Where media comes from: "inline" for bytes in the request, "url" for
      # a link the provider fetches, or "file" for a file stored with the
      # provider. Returns nil for pieces that are not media.
      getter source : String?

      # The MIME type of media, as the request gives it or as its format
      # implies, or nil.
      getter mime_type : String?

      # Creates a part. Every attribute but *kind* is optional. A *size*
      # counts characters unless *unit* says "bytes"; pass `signed: true`
      # when the piece carries a thinking signature.
      def initialize(*, kind : String | Symbol, size : Int? = nil, unit : String | Symbol | Nil = nil,
                     name : String? = nil, source : String | Symbol | Nil = nil, mime_type : String? = nil,
                     signed : Bool = false)
        @kind = kind.to_s
        @size = size.try(&.to_i64)
        @unit = size ? (unit.try(&.to_s) || "chars") : nil
        @name = name
        @source = source.try(&.to_s)
        @mime_type = mime_type
        @signed = signed
      end

      # Returns whether the piece carries a thinking signature, the token a
      # provider issues to verify replayed thinking or tool calls.
      def signed? : Bool
        @signed
      end

      # Appends the part in words, with its size and unit:
      #
      #     text (13 chars)
      #     image/png (34512 bytes)
      #     document (url)
      #     result find_tasks (6859 chars)
      #     thinking (no text), signed
      def to_s(io : IO) : Nil
        io << description
        io << ", signed" if signed?
      end

      # Returns the part as a Hash, with its size under its unit, omitting
      # attributes it does not have.
      def to_h : Hash(String, JSON::Any)
        hash = {"kind" => JSON::Any.new(kind)}
        name.try { |value| hash["name"] = JSON::Any.new(value) }
        if (size = @size) && (unit = @unit)
          hash[unit] = JSON::Any.new(size)
        end
        source.try { |value| hash["source"] = JSON::Any.new(value) }
        mime_type.try { |value| hash["mime_type"] = JSON::Any.new(value) }
        hash["signed"] = JSON::Any.new(true) if signed?
        hash
      end

      # :nodoc:
      def inspect_attributes
        to_h
      end

      private def description : String
        case kind
        when "tool_call"   then ["call", name, size && "(args #{measured})"].compact.join(" ")
        when "tool_result" then ["result", name, size && "(#{measured})"].compact.join(" ")
        when "other"       then name || "part of no known kind"
        else                    "#{mime_type || kind} (#{size ? measured : missing})"
        end
      end

      private def measured : String
        noun = case unit
               when "chars" then "char"
               when "bytes" then "byte"
               else              unit.to_s
               end
        "#{size} #{noun}#{"s" unless size == 1}"
      end

      private def missing : String
        source = @source
        return source if source && source != "inline"

        TEXT_KINDS.includes?(kind) ? "no text" : "no data"
      end
    end
  end
end
