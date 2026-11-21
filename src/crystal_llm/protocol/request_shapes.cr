# ported from lib/ruby_llm/protocol/request_shapes.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Protocol
    # Builds the RequestShape a protocol returns from `parse_request_shape`.
    # A protocol reads its payload into turns of parts, keeping each piece's
    # size and never its content, and hands them to `shape_request` with the
    # rules its provider enforces; `Analysis` then finds the problems.
    #
    # Divergences from ruby_llm:
    # - Kinds, speakers ("system", "user", "model", "tool"), sources, units,
    #   the pairing ("id" or "position"), and the rules ("signed_steps",
    #   "signed_thinking", "alternating_roles") are Strings; a Symbol is
    #   accepted where one is given.
    # - The pieces of a payload are `JSON::Any` values, and a helper reads a
    #   JSON null as nil.
    #
    # :nodoc:
    module RequestShapes
      SETTING_VALUE = /\A[\w.-]{1,40}\z/

      # A value read out of a payload: JSON, the String it holds, or nothing.
      alias Value = JSON::Any | String | Nil

      # A piece of a turn as a protocol reads it, with the ids and flags the
      # analysis needs and a shape never shows.
      class PartSpec
        property kind : String
        property measure : Int64?
        property unit : String?
        property name : String?
        property source : String?
        property mime_type : String?
        property signed : Bool
        property call_id : String?
        property result_id : String?
        property without_data : Bool

        def initialize(*, kind : String | Symbol, measure : Int? = nil, unit : String | Symbol | Nil = nil,
                       @name : String? = nil, source : String | Symbol | Nil = nil, @mime_type : String? = nil,
                       @signed : Bool = false, @call_id : String? = nil, @result_id : String? = nil,
                       @without_data : Bool = false)
          @kind = kind.to_s
          @measure = measure.try(&.to_i64)
          @unit = unit.try(&.to_s)
          @source = source.try(&.to_s)
        end

        def call? : Bool
          kind == "tool_call"
        end

        def result? : Bool
          kind == "tool_result"
        end

        def to_part : RequestShape::Part
          RequestShape::Part.new(kind: kind, size: measure, unit: unit, name: name, source: source,
            mime_type: mime_type, signed: signed)
        end
      end

      # A turn as a protocol reads it. Its speaker, "system", "user",
      # "model", or "tool", tells the analysis whose turn it is.
      class TurnSpec
        getter index : Int32
        getter role : String?
        getter speaker : String
        getter parts : Array(PartSpec)

        def initialize(*, @index : Int32, @role : String?, speaker : String | Symbol, @parts : Array(PartSpec))
          @speaker = speaker.to_s
        end

        def model? : Bool
          speaker == "model"
        end

        def to_turn : RequestShape::Turn
          RequestShape::Turn.new(index: index, role: role, parts: parts.map(&.to_part))
        end
      end

      private def shape_request(turns : Array(TurnSpec), *, payload : Hash(String, JSON::Any),
                                instructions : Array(PartSpec) = [] of PartSpec,
                                tool_names : Enumerable = [] of String,
                                thinking_settings : Hash(String, JSON::Any) = {} of String => JSON::Any,
                                pairing : String | Symbol = "id",
                                rules : Enumerable(String) | Enumerable(Symbol) = [] of String) : RequestShape
        analysis = Analysis.new(turns, pairing: pairing.to_s, rules: rules.map(&.to_s))
        kept = analysis.kept_turns
        names = [] of String
        tool_names.each { |name| shape_name(name).try { |text| names << text } }
        RequestShape.new(
          provider: @provider.slug, model: @model.try(&.id), step: analysis.step, payload_keys: payload.keys,
          thinking_settings: thinking_settings, instructions: instructions.map(&.to_part),
          turns: kept.map(&.to_turn), turn_count: turns.size, omitted_turns: turns.size - kept.size,
          tool_names: names, tool_rounds: analysis.tool_rounds, problems: analysis.problems
        )
      end

      # *parts* may nest Arrays and hold nils; both are flattened away.
      private def shape_turn(index : Int32, role : Value, speaker : String | Symbol, parts) : TurnSpec
        TurnSpec.new(index: index, role: shape_name(role), speaker: speaker, parts: shape_parts(parts))
      end

      # A turn on the user's side that carries tool results answers a model
      # turn instead of starting a new one.
      private def shape_answer(parts) : String
        shape_parts(parts).any?(&.result?) ? "tool" : "user"
      end

      private def shape_parts(parts) : Array(PartSpec)
        flat = [] of PartSpec
        collect_shape_parts(parts, flat)
        flat
      end

      private def collect_shape_parts(part : PartSpec, into : Array(PartSpec)) : Nil
        into << part
      end

      private def collect_shape_parts(part : Nil, into : Array(PartSpec)) : Nil
      end

      private def collect_shape_parts(parts : Enumerable, into : Array(PartSpec)) : Nil
        parts.each { |part| collect_shape_parts(part, into) }
      end

      private def shape_instructions(text : Value) : Array(PartSpec)
        shape_absent?(text) ? [] of PartSpec : [shape_text(text)]
      end

      private def shape_text(text : Value, *, kind : String | Symbol = "text", signed : Bool = false) : PartSpec
        PartSpec.new(kind: kind, measure: shape_length(text), signed: signed,
          without_data: kind.to_s == "text" && shape_absent?(text))
      end

      private def shape_summary(summary : Value, *, signed : Bool = false) : PartSpec
        parts = shape_list(summary)
        measure = parts.empty? ? nil : parts.sum { |part| (shape_length(shape_hash(part)["text"]?) || 0_i64) }
        PartSpec.new(kind: "thinking", measure: measure, signed: signed)
      end

      private def shape_tool_call(name : Value, arguments : Value, *, id : Value = nil, signed : Bool = false) : PartSpec
        PartSpec.new(kind: "tool_call", name: shape_name(name), measure: shape_length(arguments),
          call_id: shape_name(id), signed: signed)
      end

      # A result made of content blocks counts the characters of its text,
      # and its other blocks, such as images, follow it as parts of their
      # own. The block reads one content block in the protocol's format and
      # returns its part, parts, or nil.
      private def shape_tool_result(content : Value, *, name : Value = nil, id : Value = nil, &) : Array(PartSpec)
        result = PartSpec.new(kind: "tool_result", name: shape_name(name), result_id: shape_name(id))
        blocks = content.is_a?(JSON::Any) ? content.as_a? : nil
        unless blocks
          result.measure = shape_length(content)
          return [result]
        end

        read = [] of PartSpec
        blocks.each { |block| collect_shape_parts(yield(shape_hash(block)), read) }
        texts, others = read.partition { |part| part.kind == "text" }
        result.measure = texts.sum { |part| part.measure || 0_i64 }
        [result] + others
      end

      # :ditto:
      private def shape_tool_result(content : Value, *, name : Value = nil, id : Value = nil) : Array(PartSpec)
        result = PartSpec.new(kind: "tool_result", name: shape_name(name), result_id: shape_name(id))
        result.measure = shape_length(content)
        [result]
      end

      private def shape_other(name : Value, *, signed : Bool = false) : PartSpec
        PartSpec.new(kind: "other", name: shape_name(name), signed: signed)
      end

      private def shape_media(kind : String | Symbol | Nil, *, source : String | Symbol, size : Int? = nil,
                              unit : String | Symbol | Nil = nil, mime_type : Value = nil,
                              signed : Bool = false) : PartSpec
        type = shape_name(mime_type)
        PartSpec.new(kind: kind || shape_media_kind(type), measure: size, unit: unit, source: source,
          mime_type: type, signed: signed)
      end

      private def shape_inline(data : Value, *, kind : String | Symbol | Nil = nil, mime_type : Value = nil,
                               signed : Bool = false) : PartSpec
        shape_media(kind, source: "inline", size: shape_bytes(data), unit: "bytes", mime_type: mime_type,
          signed: signed)
      end

      private def shape_file(*, kind : String | Symbol | Nil = nil, mime_type : Value = nil) : PartSpec
        shape_media(kind, source: "file", mime_type: mime_type)
      end

      # A URL field can hold a data URI instead of a link.
      private def shape_url(url : Value, *, kind : String | Symbol | Nil = nil, mime_type : Value = nil) : PartSpec
        text = shape_string(url)
        return shape_media(kind, source: "url", mime_type: mime_type) unless text && text.starts_with?("data:")

        header, _, data = text.partition(',')
        shape_inline(data, kind: kind, mime_type: header.lchop("data:").split(';').first?)
      end

      private def shape_media_kind(mime_type : String?) : String
        type = mime_type.to_s
        return "image" if Files::MimeType.image?(type)
        return "audio" if Files::MimeType.audio?(type)
        return "video" if Files::MimeType.video?(type)

        "document"
      end

      private def shape_tool_name(tool : Value) : JSON::Any?
        fields = shape_hash(tool)
        Support::JSONValue.presence(fields["name"]?) || Support::JSONValue.presence(fields["type"]?)
      end

      # Thinking settings are short words and numbers, such as an effort or
      # a budget, so anything else is left out rather than risk content.
      private def shape_settings(settings : Value, *names : String) : Hash(String, JSON::Any)
        shape_hash(settings).select do |key, value|
          next false unless names.includes?(key)

          case raw = value.raw
          when Int64, Float64, Bool then true
          when String               then raw.matches?(SETTING_VALUE)
          else                           false
          end
        end
      end

      private def shape_signature?(signature : Value) : Bool
        text = shape_string(signature)
        !text.nil? && !text.empty?
      end

      private def shape_name(value) : String?
        text = value.is_a?(JSON::Any) ? value.as_s? : (value.is_a?(String) ? value : nil)
        text unless text.nil? || text.empty?
      end

      private def shape_length(value : Value) : Int64?
        case value
        when Nil    then nil
        when String then value.size.to_i64
        else
          case raw = value.raw
          when Nil    then nil
          when String then raw.size.to_i64
          else             value.to_json.size.to_i64
          end
        end
      end

      # Base64 carries three bytes in every four characters, and its padding
      # marks the missing bytes of the last group.
      private def shape_bytes(data : Value) : Int64?
        text = shape_string(data)
        return unless text

        ((text.size - text.count("\r\n")) * 3 // 4).to_i64 - {text.count('='), 2}.min
      end

      private def shape_hash(value : Value) : Hash(String, JSON::Any)
        (value.is_a?(JSON::Any) ? value.as_h? : nil) || {} of String => JSON::Any
      end

      private def shape_list(value : Value) : Array(JSON::Any)
        (value.is_a?(JSON::Any) ? value.as_a? : nil) || [] of JSON::Any
      end

      private def shape_string(value : Value) : String?
        value.is_a?(JSON::Any) ? value.as_s? : value
      end

      private def shape_absent?(value : Value) : Bool
        value.nil? || (value.is_a?(JSON::Any) && value.raw.nil?)
      end
    end
  end
end
