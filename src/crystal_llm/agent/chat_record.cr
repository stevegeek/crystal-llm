# Crystal-only: the persisted chat an Agent creates and finds through
# `Agent.chat_class` (ruby_llm: an ActiveRecord model with `acts_as_chat`,
# which the core gem duck-types). A persistence library implements it.
module CrystalLLM
  class Agent
    # What a record of `Agent.chat_class` answers. Its class answers, as
    # class methods, `create(*, model : String?, provider : String?,
    # protocol : String?, assume_model_exists : Bool) : self`, the same
    # `create!`, which raises when the record is invalid, and `find(id) :
    # self`.
    #
    # The agent configures the record's `to_llm` chat; the record keeps
    # the instructions, which it persists unless told not to. It sets the
    # chat options (`protocol=`, `assume_model_exists=`) before it first
    # asks for `to_llm`, and a record that answers `with_context(context :
    # Context)` is given the agent's context before then too, so it can
    # build its chat with that configuration, as ruby_llm's record does.
    module ChatRecord
      # The Chat the record stands for.
      abstract def to_llm : Chat

      # Whether the record is saved.
      abstract def persisted? : Bool

      # The id of the model the record saved, or nil.
      abstract def model_id : String?

      # The provider the record saved, or nil.
      abstract def provider : String?

      # The protocol the record saved, or nil.
      abstract def protocol : String?

      abstract def protocol=(protocol : String?)

      abstract def assume_model_exists=(value : Bool)

      # Sets the system instructions as `Chat#with_instructions` does, and
      # saves them unless *persist* is false.
      abstract def with_instructions(instructions : String?, *, append : Bool,
                                     cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool)

      # Whether the record already holds *instructions*, each `{text,
      # cache_until_here}`, as its last system messages, so applying them
      # again would only rewrite them.
      abstract def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
    end

    # The record an agent wraps, as procs over it built where its class is
    # known (`RecordHandle.for`), so the agent never calls a method on a
    # value typed `ChatRecord`. When several classes that share a parent
    # include `ChatRecord` (persistence models), Crystal merges a stored
    # `ChatRecord?` into the parent's virtual type and looks each call up
    # on every subclass of that parent, which does not compile.
    #
    # Crystal-only: ruby_llm's agent duck-types the record directly.
    class RecordHandle
      # The procs a handle calls.
      #
      # :nodoc:
      record Procs,
        to_llm : Proc(Chat),
        persisted : Proc(Bool),
        model_id : Proc(String?),
        provider : Proc(String?),
        protocol : Proc(String?),
        set_protocol : Proc(String?, Nil),
        set_assume_model_exists : Proc(Bool, Nil),
        with_instructions : Proc(String?, Bool, Bool | Hash(String, JSON::Any), Bool, Nil),
        system_instructions_persisted : Proc(Array({String, Bool | Hash(String, JSON::Any)}), Bool),
        with_context : Proc(Context, Nil)?,
        record : Proc(ChatRecord)

      # :nodoc:
      def initialize(@procs : Procs)
      end

      # A handle over *record*, a value of a class that includes
      # `ChatRecord`. Call it with a value of the concrete class: given a
      # value typed `ChatRecord`, each call is looked up on every includer.
      def self.for(record : T) : RecordHandle forall T
        {% raise "#{T} does not include CrystalLLM::Agent::ChatRecord" unless T <= ::CrystalLLM::Agent::ChatRecord %}
        with_context = if record.responds_to?(:with_context)
                         ->(context : Context) do
                           target = record
                           target.with_context(context) if target.responds_to?(:with_context)
                           nil
                         end
                       end
        new(Procs.new(
          to_llm: -> { record.to_llm.as(Chat) },
          persisted: -> { record.persisted? == true },
          model_id: -> { record.model_id.as(String?) },
          provider: -> { record.provider.as(String?) },
          protocol: -> { record.protocol.as(String?) },
          set_protocol: ->(value : String?) { record.protocol = value; nil },
          set_assume_model_exists: ->(value : Bool) { record.assume_model_exists = value; nil },
          with_instructions: ->(instructions : String?, append : Bool, cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool) do
            record.with_instructions(instructions, append: append, cache_until_here: cache_until_here, persist: persist)
            nil
          end,
          system_instructions_persisted: ->(instructions : Array({String, Bool | Hash(String, JSON::Any)})) do
            record.system_instructions_persisted?(instructions) == true
          end,
          with_context: with_context,
          record: -> { record.as(ChatRecord) },
        ))
      end

      # The record's `to_llm` chat.
      def to_llm : Chat
        @procs.to_llm.call
      end

      # Whether the record is saved.
      def persisted? : Bool
        @procs.persisted.call
      end

      # The id of the model the record saved, or nil.
      def model_id : String?
        @procs.model_id.call
      end

      # The provider the record saved, or nil.
      def provider : String?
        @procs.provider.call
      end

      # The protocol the record saved, or nil.
      def protocol : String?
        @procs.protocol.call
      end

      def protocol=(value : String?) : String?
        @procs.set_protocol.call(value)
        value
      end

      def assume_model_exists=(value : Bool) : Bool
        @procs.set_assume_model_exists.call(value)
        value
      end

      # The record's `with_instructions`.
      def with_instructions(instructions : String?, *, append : Bool,
                            cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool) : Nil
        @procs.with_instructions.call(instructions, append, cache_until_here, persist)
      end

      # The record's `system_instructions_persisted?`.
      def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
        @procs.system_instructions_persisted.call(instructions)
      end

      # Whether the record answers `with_context`.
      def takes_context? : Bool
        !@procs.with_context.nil?
      end

      # Gives the record *context* through its `with_context`, when it
      # answers one; does nothing otherwise.
      def with_context(context : Context) : Nil
        @procs.with_context.try(&.call(context))
      end

      # The record itself, typed as the contract: cast it to its class
      # (`handle.record.as(MyChat)`) to reach the rest of its API.
      #
      # Divergence from a `Reference` getter: Crystal does not allow
      # `Reference` as the type of a stored value, so the record is kept
      # in a closure. A `ChatRecord` value (not nilable) dispatches over
      # the includers only; a `ChatRecord?` one merges as described above.
      def record : ChatRecord
        @procs.record.call
      end
    end

    # The class `chat_class` names, as procs over it.
    #
    # :nodoc:
    class ChatClass
      # The class, or its name, as `chat_class` was given it.
      getter declared : String

      def initialize(@declared : String, @create : Proc(Hash(String, ChatOption), Bool, RecordHandle),
                     @find : Proc(String | Int64, RecordHandle), @matches : Proc(ChatRecord, Bool))
      end

      def self.for(declared : String, klass : T.class) : ChatClass forall T
        create = ->(options : Hash(String, ChatOption), bang : Bool) do
          model = options["model"]?
          model = model.id if model.is_a?(Model)
          model_id = model.as?(String)
          provider = options["provider"]?.as?(String)
          protocol = options["protocol"]?.as?(String)
          assume = options["assume_model_exists"]? == true
          record = if bang
                     klass.create!(model: model_id, provider: provider, protocol: protocol, assume_model_exists: assume)
                   else
                     klass.create(model: model_id, provider: provider, protocol: protocol, assume_model_exists: assume)
                   end
          RecordHandle.for(record)
        end
        find = ->(id : String | Int64) { RecordHandle.for(klass.find(id)) }
        new(declared, create, find, ->(record : ChatRecord) { record.is_a?(T) })
      end

      def create(options : Hash(String, ChatOption), *, bang : Bool) : RecordHandle
        @create.call(options, bang)
      end

      def find(id : String | Int64) : RecordHandle
        @find.call(id)
      end

      # Whether the handle's record is of the class.
      def matches?(handle : RecordHandle) : Bool
        @matches.call(handle.record)
      end

      # Whether *record* is of the class.
      def matches?(record : ChatRecord) : Bool
        @matches.call(record)
      end
    end
  end
end
