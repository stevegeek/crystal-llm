# ported from lib/ruby_llm/evaluation/evidence.rb @ ruby_llm 2.3.0
require "base64"
require "big"
require "json"

module CrystalLLM
  class Evaluation
    # What an evaluator sees of the value `Evaluation#perform` returned: its
    # primary output, the retained messages and tool calls, the attachments
    # to send apart from the text, and the value as portable data.
    #
    # Divergences from ruby_llm:
    # - `data` is a `JSON::Any` (see `Judge::Data`): Symbols become Strings,
    #   integers `Int64`, and an Integer Hash key its String.
    # - `output` is a `Returned` (the content String of a conversation or
    #   Message, otherwise the value itself).
    # - An attachment is an Attachment or, for media, the data URI or URL
    #   string ruby_llm keeps.
    # - A value is converted by its compile-time type: a type with its own
    #   `to_h` is read through it (ruby_llm: anything that responds to
    #   `to_h`), and the Structs ruby_llm reads with `Struct#to_h`
    #   (`Rerank::Result`, `OCR::Page`) are read by their fields.
    #
    # :nodoc:
    class Evidence
      # Converts values of one type into evidence, as `Evaluation.adapt`
      # declares.
      abstract class Adapter
        # Returns the name of the type this adapter converts.
        abstract def type_name : String

        # Returns whether this adapter converts *value*.
        def matches?(value) : Bool
          false
        end

        # Converts *value* with the adapter's block.
        def apply(value, evidence : Evidence, parents : Array(UInt64)) : JSON::Any
          raise ArgumentError.new("#{type_name} adapter applied to #{value.class}")
        end

        # :nodoc:
        class Of(T, U) < Adapter
          def initialize(&@block : T -> U)
          end

          def type_name : String
            T.name
          end

          def matches?(value : T) : Bool
            true
          end

          def matches?(value) : Bool
            false
          end

          def apply(value : T, evidence : Evidence, parents : Array(UInt64)) : JSON::Any
            evidence.serialize(@block.call(value), parents)
          end

          def apply(value, evidence : Evidence, parents : Array(UInt64)) : JSON::Any
            raise ArgumentError.new("#{T} adapter applied to #{value.class}")
          end
        end
      end

      # What an attachment of the evidence can be.
      alias Item = Attachment | String

      getter output : Returned
      getter messages : Array(Message)
      getter tool_calls : Array(ToolCall)
      getter attachments : Array(Item)
      getter data : JSON::Any = JSON::Any.new(nil)

      @adapters : Array(Adapter)

      def initialize(result : T, *, adapters : Array(Adapter) = [] of Adapter) forall T
        @adapters = adapters
        @attachments = [] of Item
        conversation = Evidence.conversation(result)
        @messages = Evidence.messages_of(conversation)
        @tool_calls = @messages.flat_map(&.tool_calls.to_a)
        Evidence.tool_call(result).try { |call| @tool_calls << call }
        @output = Returned.of(Evidence.primary_output(conversation, @messages, result))
        @data = serialize(conversation)
      end

      # The conversation a result stands for: an Agent's chat, a record's
      # `to_llm`, or the result itself.
      def self.conversation(result : Agent) : Chat
        result.chat
      end

      # :ditto:
      def self.conversation(result : T) forall T
        {% if T.union? %}
          case result
          {% for type in T.union_types %}
            when {{ type }} then conversation(result)
          {% end %}
          end
        {% elsif T.has_method?(:to_llm) || T.ancestors.any?(&.has_method?(:to_llm)) %}
          result.to_llm
        {% else %}
          result
        {% end %}
      end

      # The messages a conversation retains: a Chat's, or a Message alone.
      def self.messages_of(conversation : Chat) : Array(Message)
        conversation.messages.dup
      end

      # :ditto:
      def self.messages_of(conversation : Message) : Array(Message)
        [conversation]
      end

      # :ditto:
      def self.messages_of(conversation) : Array(Message)
        [] of Message
      end

      # The result itself when it is a ToolCall: requested calls are
      # evidence without being run.
      def self.tool_call(result : ToolCall) : ToolCall?
        result
      end

      # :ditto:
      def self.tool_call(result) : ToolCall?
        nil
      end

      # The primary output of *result*: the last assistant answer of a
      # conversation, the content of a Message, otherwise the result itself.
      def self.primary_output(conversation : Chat, messages : Array(Message), result) : String?
        answer(messages)
      end

      # :ditto:
      def self.primary_output(conversation : Message, messages : Array(Message), result) : String?
        conversation.content
      end

      # :ditto:
      def self.primary_output(conversation, messages : Array(Message), result)
        result
      end

      # The answer *messages* end with: the result a tool halted the last turn
      # with, otherwise the last assistant message that is no compaction.
      def self.answer(messages : Array(Message)) : String?
        messages = messages.reject(&.compaction?)
        message = halted_result(messages) || messages.reverse.find { |candidate| candidate.role == "assistant" }
        message.try(&.content)
      end

      private def self.halted_result(messages : Array(Message)) : Message?
        calls = messages.reverse.find(&.tool_call?).try(&.tool_calls.try(&.keys)) || [] of String
        return unless (calls - messages.compact_map(&.tool_call_id)).empty?

        messages.reverse_each do |message|
          return unless message.tool_result?
          return message if message.halted?
        end
      end

      # What `primary_output` returns for *result*, for `typeof`: it reads
      # the result's type, not a conversation's messages.
      def self.output_sample(result)
        primary_output(conversation(result), [] of Message, result)
      end

      # Converts *value* and what it holds into evidence.
      def serialize(value : String | Symbol | Bool | Nil | Int | Float, ancestors : Array(UInt64) = [] of UInt64) : JSON::Any
        Judge::Data.resolved(Judge::Data.copy(value))
      end

      # :ditto:
      def serialize(value : T, ancestors : Array(UInt64) = [] of UInt64) : JSON::Any forall T
        parents = ancestors
        if id = Evidence.reference_id(value)
          raise ArgumentError.new("Evaluation evidence contains a cycle") if ancestors.includes?(id)

          parents = ancestors + [id]
        end
        @adapters.each do |adapter|
          return adapter.apply(value, self, parents) if adapter.matches?(value)
        end

        serialize_value(value, parents)
      end

      private def serialize_value(value : Agent, parents : Array(UInt64)) : JSON::Any
        serialize(value.chat, parents)
      end

      private def serialize_value(value : Chat, parents : Array(UInt64)) : JSON::Any
        conversation_data(value, parents)
      end

      private def serialize_value(value : Message, parents : Array(UInt64)) : JSON::Any
        message_data(value, parents)
      end

      private def serialize_value(value : ToolCall, parents : Array(UInt64)) : JSON::Any
        serialize(value.to_h.reject("thought_signature"), parents)
      end

      private def serialize_value(value : ToolCall::Collection, parents : Array(UInt64)) : JSON::Any
        serialize(value.to_h, parents)
      end

      private def serialize_value(value : Image | Video | Speech, parents : Array(UInt64)) : JSON::Any
        media_data(value)
      end

      private def serialize_value(value : Attachment, parents : Array(UInt64)) : JSON::Any
        attachment_data(value)
      end

      private def serialize_value(value : JSON::Any, parents : Array(UInt64)) : JSON::Any
        Judge::Data.resolved(Judge::Data.copy(value))
      end

      private def serialize_value(value : Hash, parents : Array(UInt64)) : JSON::Any
        serialize_hash(value, parents)
      end

      private def serialize_value(value : NamedTuple, parents : Array(UInt64)) : JSON::Any
        serialize_hash(value.to_h, parents)
      end

      private def serialize_value(value : Array | Tuple | Deque, parents : Array(UInt64)) : JSON::Any
        items = [] of JSON::Any
        value.each { |item| items << serialize(item, parents) }
        JSON::Any.new(items)
      end

      # The numbers ruby_llm sends as Floats (BigDecimal, Rational).
      private def serialize_value(value : Number, parents : Array(UInt64)) : JSON::Any
        Judge::Data.resolved(Judge::Data.copy(value.to_f64))
      end

      private def serialize_value(value : Embedding, parents : Array(UInt64)) : JSON::Any
        serialize({"model" => value.model, "vectors" => value.raw_vectors, "sparse_vectors" => value.sparse_vectors}, parents)
      end

      private def serialize_value(value : Transcription, parents : Array(UInt64)) : JSON::Any
        serialize({"model" => value.model, "text" => value.text, "language" => value.language,
                   "duration" => value.duration, "segments" => value.segments, "words" => value.words}, parents)
      end

      private def serialize_value(value : OCR, parents : Array(UInt64)) : JSON::Any
        serialize({"model" => value.model, "markdown" => value.markdown, "pages" => value.pages}, parents)
      end

      private def serialize_value(value : OCR::Page, parents : Array(UInt64)) : JSON::Any
        serialize({"index" => value.index, "markdown" => value.markdown, "images" => value.images,
                   "tables" => value.tables, "raw" => value.raw}, parents)
      end

      private def serialize_value(value : Rerank, parents : Array(UInt64)) : JSON::Any
        serialize({"model" => value.model, "results" => value.results}, parents)
      end

      private def serialize_value(value : Rerank::Result, parents : Array(UInt64)) : JSON::Any
        serialize({"index" => value.index, "document" => value.document, "score" => value.score}, parents)
      end

      private def serialize_value(value : Moderation, parents : Array(UInt64)) : JSON::Any
        serialize({"model" => value.model, "results" => value.results}, parents)
      end

      private def serialize_value(value : Moderation::Result, parents : Array(UInt64)) : JSON::Any
        serialize({"flagged" => value.flagged?, "categories" => value.categories,
                   "category_scores" => value.category_scores}, parents)
      end

      private def serialize_value(value : Tokenization, parents : Array(UInt64)) : JSON::Any
        serialize({"model" => value.model, "ids" => value.ids}, parents)
      end

      private def serialize_value(value : ServerToolCall, parents : Array(UInt64)) : JSON::Any
        serialize({"type" => value.type, "name" => value.name, "id" => value.id, "input" => value.input,
                   "result" => value.result}, parents)
      end

      private def serialize_value(value : Judgment, parents : Array(UInt64)) : JSON::Any
        serialize(value.to_h, parents)
      end

      # An Enumerable is not read through `to_h`, which reads pairs, not
      # the object.
      private def serialize_value(value : Enumerable, parents : Array(UInt64)) : JSON::Any
        raise ArgumentError.new("Cannot evaluate #{value.class}; declare an adapter with adapt")
      end

      # An object with its own `to_h` is read through it.
      private def serialize_value(value : T, parents : Array(UInt64)) : JSON::Any forall T
        {% if T.union? %}
          case value
          {% for type in T.union_types %}
            when {{ type }} then serialize_value(value, parents)
          {% end %}
          else
            raise ArgumentError.new("Cannot evaluate #{value.class}; declare an adapter with adapt")
          end
        {% elsif T.has_method?(:to_h) || T.ancestors.any?(&.has_method?(:to_h)) %}
          serialize(value.to_h, parents)
        {% else %}
          raise ArgumentError.new("Cannot evaluate #{value.class}; declare an adapter with adapt")
        {% end %}
      end

      # The identity of a Reference, to detect cycles; nil for a value.
      def self.reference_id(value : Reference) : UInt64?
        value.object_id
      end

      # :ditto:
      def self.reference_id(value) : UInt64?
        nil
      end

      private def serialize_hash(value : Hash, parents : Array(UInt64)) : JSON::Any
        names = value.keys.map(&.to_s)
        raise ArgumentError.new("Duplicate evaluation evidence keys") unless names.uniq.size == names.size

        entries = {} of String => JSON::Any
        value.each do |key, item|
          unless key.is_a?(String) || key.is_a?(Symbol) || key.is_a?(Bool) || key.is_a?(Int)
            raise ArgumentError.new("Judgment data keys must be Strings, Symbols, or booleans")
          end

          entries[key.to_s] = serialize(item, parents)
        end
        JSON::Any.new(entries)
      end

      private def conversation_data(chat : Chat, parents : Array(UInt64)) : JSON::Any
        JSON::Any.new({
          "output"            => JSON::Any.new(Evidence.answer(chat.messages)),
          "messages"          => serialize(chat.messages, parents),
          "complete"          => JSON::Any.new(chat.complete?),
          "waiting"           => JSON::Any.new(chat.waiting?),
          "pending_questions" => JSON::Any.new(chat.pending_questions.map { |question| JSON::Any.new(question.id) }),
          "cancelled"         => JSON::Any.new(chat.cancelled?),
          "model"             => JSON::Any.new(chat.model.id),
        })
      end

      private def message_data(message : Message, parents : Array(UInt64)) : JSON::Any
        JSON::Any.new({
          "role"              => JSON::Any.new(message.role),
          "content"           => JSON::Any.new(message.content),
          "model"             => JSON::Any.new(message.model),
          "finish_reason"     => JSON::Any.new(message.finish_reason),
          "tool_calls"        => serialize(message.tool_calls, parents),
          "tool_call_id"      => JSON::Any.new(message.tool_call_id),
          "citations"         => serialize(message.citations, parents),
          "server_tool_calls" => serialize(message.server_tool_calls, parents),
          "attachments"       => JSON::Any.new(message.attachments.map { |attachment| attachment_data(attachment) }),
        })
      end

      private def attachment_data(attachment : Attachment) : JSON::Any
        @attachments << attachment
        JSON::Any.new({
          "attachment"   => JSON::Any.new(@attachments.size.to_i64),
          "filename"     => JSON::Any.new(attachment.filename),
          "content_type" => JSON::Any.new(attachment.mime_type),
        })
      end

      private def media_data(media : Image | Video | Speech) : JSON::Any
        data = case media
               when Image then media.data
               else            media.data.try { |bytes| Base64.strict_encode(bytes) }
               end
        source = data ? "data:#{media.mime_type};base64,#{data}" : media_url(media)
        raise ArgumentError.new("Media result has no content") unless source

        @attachments << source
        JSON::Any.new({
          "attachment"   => JSON::Any.new(@attachments.size.to_i64),
          "content_type" => JSON::Any.new(media.mime_type),
          "model"        => JSON::Any.new(media.model),
        })
      end

      private def media_url(media : Image | Video) : String?
        media.url
      end

      private def media_url(media : Speech) : String?
        nil
      end
    end
  end
end
