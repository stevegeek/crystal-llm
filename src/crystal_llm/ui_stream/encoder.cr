# Crystal-only: what the two protocols of a UIStream share. ruby_llm calls
# the same methods on AISDK and AGUI without a common class.
require "base64"
require "json"

module CrystalLLM
  class UIStream
    # One message of a chat with the id a page knows it by.
    #
    # :nodoc:
    record Entry, id : String, message : Message

    # Returns the ids among those given of the calls a person declined.
    #
    # :nodoc:
    alias Denied = Proc(Array(String), Array(String))

    # Turns what happens in a run into the events of one protocol.
    #
    # :nodoc:
    abstract class Encoder
      # An event, or any JSON object a front end reads.
      alias Event = Hash(String, JSON::Any)

      # The part being streamed: its kind, "text" or "reasoning", and its id.
      record Part, kind : String, id : String

      @tokens = [] of Tokens
      @streamed = [] of String
      @open : Part? = nil
      @last : Message? = nil

      abstract def headers : Hash(String, String)
      abstract def done : String?
      abstract def start : Array(Event)
      abstract def continue(messages : Array(Message)) : Nil
      abstract def reply(message : Message) : Array(Event)
      abstract def tool_result(message : Message, *, messages : Array(Message), denied : Bool) : Array(Event)
      abstract def retry(entries : Array(Entry)) : Array(Event)
      abstract def finish(questions : Array(Question), entries : Array(Entry)) : Array(Event)
      abstract def cancelled : Array(Event)
      abstract def error(text : String) : Array(Event)

      private abstract def delta_events(kind : String, delta : String) : Array(Event)

      def frame(event : Event) : String
        "data: #{event.to_json}\n\n"
      end

      def text(delta : String) : Array(Event)
        delta_events("text", delta)
      end

      def thinking(delta : String) : Array(Event)
        delta_events("reasoning", delta)
      end

      # The parts of *message* that its model did not stream.
      private def unstreamed(message : Message) : Array(Event)
        events = [] of Event
        { {"reasoning", message.thinking.try(&.text)}, {"text", message.content} }.each do |kind, whole|
          next if @streamed.includes?(kind) || whole.nil? || whole.empty?

          events.concat(delta_events(kind, whole))
        end
        events
      end

      # An event from keyword arguments, without its nil values.
      protected def self.event(**fields) : Event
        Support::JSONValue.compact(Support::JSONValue.object(**fields))
      end

      private def event(**fields) : Event
        Encoder.event(**fields)
      end

      # Ruby's `Array(value)`: null is empty, a scalar is one element, and an
      # object is its pairs.
      protected def self.list(value : JSON::Any?) : Array(JSON::Any)
        case raw = value.try(&.raw)
        when Nil   then [] of JSON::Any
        when Array then raw
        when Hash  then raw.map { |key, item| JSON::Any.new([JSON::Any.new(key), item]) }
        else            [JSON::Any.new(raw)]
        end
      end

      # The parts in *values*, which have to be objects.
      protected def self.parts(values : Array(JSON::Any)) : Array(Event)
        values.map do |value|
          value.as_h? || raise ArgumentError.new("Each part of a message must be an object.")
        end
      end

      # The text of the text parts, a line for each.
      protected def self.text_of(parts : Array(Event)) : String
        parts.select { |part| part["type"]? == "text" }.compact_map { |part| Support::JSONValue.string?(part["text"]?) }
          .join("\n")
      end

      protected def self.decode(data : String) : String
        raise ArgumentError.new("A file's data is not Base64.") unless data.bytesize % 4 == 0

        Base64.decode_string(data)
      rescue Base64::Error
        raise ArgumentError.new("A file's data is not Base64.")
      end

      # The pages *message* cites or its web searches found, each once.
      protected def self.pages(message : Message) : Array({String, String?})
        pages = [] of {String, String?}
        message.citations.each { |citation| citation.url.try { |url| pages << {url, citation.title} } }
        message.web_sources.each { |source| pages << {source.url, source.title} }
        pages.uniq!(&.first)
      end
    end
  end
end
