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

    # The class `chat_class` names, as procs over it.
    #
    # :nodoc:
    class ChatClass
      # The class, or its name, as `chat_class` was given it.
      getter declared : String

      def initialize(@declared : String, @create : Proc(Hash(String, ChatOption), Bool, ChatRecord),
                     @find : Proc(String | Int64, ChatRecord), @matches : Proc(ChatRecord, Bool))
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
          record.as(ChatRecord)
        end
        find = ->(id : String | Int64) { klass.find(id).as(ChatRecord) }
        new(declared, create, find, ->(record : ChatRecord) { record.is_a?(T) })
      end

      def create(options : Hash(String, ChatOption), *, bang : Bool) : ChatRecord
        @create.call(options, bang)
      end

      def find(id : String | Int64) : ChatRecord
        @find.call(id)
      end

      def matches?(record : ChatRecord) : Bool
        @matches.call(record)
      end
    end
  end
end
