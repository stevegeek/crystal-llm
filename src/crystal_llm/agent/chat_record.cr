# Crystal-only: the persisted chat an Agent creates and finds through
# `Agent.chat_class` (ruby_llm: an ActiveRecord model with `acts_as_chat`,
# which the core gem duck-types). A persistence library implements it.
module CrystalLLM
  class Agent
    # What a record of `Agent.chat_class` answers. Its class answers, as
    # class methods, `create(*, model : String?, provider : String?,
    # protocol : String?, assume_model_exists : Bool) : self`, the same
    # `create!`, which raises when the record is invalid, and `find(id) :
    # self`. A caller's `context:` is given to a `create` that takes
    # `context : Context?`; without it, one is refused.
    #
    # A class takes part in the agent's `context` before a record is saved,
    # so the record resolves its model with it, when its `create` and
    # `create!` also take a block, which they give the new record before
    # they save it, and its records answer `defer_context(& : ->)`, which
    # keeps the block and calls it once, when the record is valid and before
    # it resolves its model, and `discard_deferred_context`, which drops a
    # block not called yet and, for a record that was not saved, puts back
    # the context and the model the block replaced. The agent calls
    # `discard_deferred_context` when `create` returns or raises. For any
    # other class the context applies once the record is created.
    #
    # The agent configures the record's `to_llm` chat; the record keeps
    # the instructions, which it persists unless told not to. It sets the
    # chat options (`protocol=`, `assume_model_exists=`) before it first
    # asks for `to_llm`, and a record that answers `with_context(context :
    # Context)` is given the agent's context before then too, so it can
    # build its chat with that configuration, as ruby_llm's record does.
    #
    # A record may also answer the chat operations `ask`, `say`,
    # `ask_later`, `complete`, `generate`, `run_tools`, `step`, `compact`,
    # and `count_tokens`, with the arguments `Chat`'s take (`ask`, `say`,
    # `complete`, `generate`, and `step` also in their streaming form, with
    # a `&block : Chunk ->`). An Agent bound to the record sends each form
    # the record defines to the record, which persists what it runs, as
    # ruby_llm's agent does with its record; the others run on `to_llm` (see
    # `RecordHandle.for`). `ask`, `say`, and `generate` may return nil (a
    # record that leaves a run to another process does): the agent raises
    # `NoReply` then, since its own return a Message.
    #
    # A record that keeps the questions and decisions of its calls answers
    # `pending_questions : Array(Question)`, `waiting? : Bool`,
    # `answer(question, value : JSON::Any?, values : Hash(String,
    # JSON::Any))`, `decline(question, note)`, and `approve(question, *,
    # remember, arguments)`, as `Chat` does. The agent and `UIStream` then
    # ask the record, so a decision is saved for every process.
    #
    # A record that keeps its files itself answers `with_file_store(*,
    # inline_limit : Int32 | Bool, tools : Array(String))`, with no store
    # given: an agent's `file_store` declaration without a store calls it,
    # as ruby_llm's agent calls its record's, so the chat gets the record's
    # store rather than a new `FileStore::Memory`.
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

    # A record's `ask`, `say`, or `generate` returned no Message, as one
    # that leaves the run to another process does.
    class NoReply < Error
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
        record : Proc(ChatRecord),
        ask : AskOperation? = nil,
        ask_stream : AskStreamOperation? = nil,
        say : AskOperation? = nil,
        say_stream : AskStreamOperation? = nil,
        ask_later : Proc(String | MCP::Prompt | Nil, QueuedMessage::Attachments, Nil)? = nil,
        complete : Proc(Message?)? = nil,
        complete_stream : Proc(Proc(CrystalLLM::Chunk, Nil), Message?)? = nil,
        generate : Proc(Message)? = nil,
        generate_stream : Proc(Proc(CrystalLLM::Chunk, Nil), Message)? = nil,
        run_tools : Proc(Nil)? = nil,
        step : Proc(Message?)? = nil,
        step_stream : Proc(Proc(CrystalLLM::Chunk, Nil), Message?)? = nil,
        compact : Proc(String?, String | Model | Nil, Message?)? = nil,
        count_tokens : Proc(String?, Int64)? = nil,
        with_file_store : Proc(Int32 | Bool, Array(String), Nil)? = nil,
        context : Proc(Context?)? = nil,
        defer_context : Proc(Proc(Nil), Nil)? = nil,
        discard_deferred_context : Proc(Nil)? = nil,
        waiting : Proc(Bool)? = nil,
        pending_questions : Proc(Array(Question))? = nil,
        answer : Proc(Question | String, JSON::Any?, Hash(String, JSON::Any), Nil)? = nil,
        decline : Proc(Question | ToolCall | String, JSON::Any?, Nil)? = nil,
        approve : Proc(Question | ToolCall | String, Bool, Hash(String, JSON::Any)?, Nil)? = nil

      # The record's `ask` or `say`: the message and its attachments.
      #
      # :nodoc:
      alias AskOperation = Proc(String | MCP::Prompt | Nil, QueuedMessage::Attachments, Message)

      # The streaming form of `AskOperation`, with the block.
      #
      # :nodoc:
      alias AskStreamOperation = Proc(String | MCP::Prompt | Nil, QueuedMessage::Attachments, Proc(CrystalLLM::Chunk, Nil), Message)

      # :nodoc:
      def initialize(@procs : Procs)
      end

      # A handle over *record*, a value of a class that includes
      # `ChatRecord`. Call it with a value of the concrete class: given a
      # value typed `ChatRecord`, each call is looked up on every includer.
      #
      # The record's chat operations (see `ChatRecord`) become the
      # handle's, each form the record defines: a method of that name that
      # takes a block for a streaming form, one that does not for the other,
      # and for `ask`, `say`, and `ask_later` one that takes `with:`. The
      # others run on the record's `to_llm`. Which forms the record defines
      # is read from its class and ancestors when the program is compiled.
      def self.for(record : T) : RecordHandle forall T
        {% raise "#{T} does not include CrystalLLM::Agent::ChatRecord" unless T <= ::CrystalLLM::Agent::ChatRecord %}
        with_context = if record.responds_to?(:with_context)
                         ->(context : Context) do
                           target = record
                           target.with_context(context) if target.responds_to?(:with_context)
                           nil
                         end
                       end
        {% begin %}
          {% plain = {} of StringLiteral => BoolLiteral %}
          {% streaming = {} of StringLiteral => BoolLiteral %}
          {% store = false %}
          {% takes_options = false %}
          {% for type in [T] + T.ancestors %}
            {% for method in type.methods %}
              {% name = method.name.stringify %}
              {% if name == "with_file_store" && !method.accepts_block? &&
                      (method.args.empty? || method.splat_index == 0 || method.args[0].default_value) %}
                {% store = true %}
              {% end %}
              {% if name == "answer" && method.args.size < 3 %}
                {% name = "" %}
              {% end %}
              {% if !%w[ask say ask_later].includes?(name) || method.args.any? { |arg| arg.name.stringify == "with" } %}
                {% if method.accepts_block? %}
                  {% streaming[name] = true %}
                {% else %}
                  {% plain[name] = true %}
                  {% takes_options = true if name == "compact" && method.args.any? { |arg| arg.name.stringify == "model" } %}
                {% end %}
              {% end %}
            {% end %}
          {% end %}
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
          {% for name in %w[ask say] %}
            {{ name.id }}: {% if plain[name] %}
              ->(message : String | MCP::Prompt | Nil, attachments : QueuedMessage::Attachments) do
                record.{{ name.id }}(message, with: attachments).as(Message?) ||
                  raise NoReply.new("#{T}" + {{ "#" + name + " returned no Message" }})
              end,
            {% else %}
              nil,
            {% end %}
            {{ name.id }}_stream: {% if streaming[name] %}
              ->(message : String | MCP::Prompt | Nil, attachments : QueuedMessage::Attachments,
                 stream : Proc(CrystalLLM::Chunk, Nil)) do
                record.{{ name.id }}(message, with: attachments, &stream).as(Message?) ||
                  raise NoReply.new("#{T}" + {{ "#" + name + " returned no Message" }})
              end,
            {% else %}
              nil,
            {% end %}
          {% end %}
          ask_later: {% if plain["ask_later"] %}
            ->(message : String | MCP::Prompt | Nil, attachments : QueuedMessage::Attachments) do
              record.ask_later(message, with: attachments)
              nil
            end,
          {% else %}
            nil,
          {% end %}
          {% for name in %w[complete generate step] %}
            {% required = name == "generate" %}
            {{ name.id }}: {% if plain[name] %}
              -> do
                {% if required %}
                  record.{{ name.id }}.as(Message?) || raise NoReply.new("#{T}" + {{ "#" + name + " returned no Message" }})
                {% else %}
                  record.{{ name.id }}.as(Message?)
                {% end %}
              end,
            {% else %}
              nil,
            {% end %}
            {{ name.id }}_stream: {% if streaming[name] %}
              ->(stream : Proc(CrystalLLM::Chunk, Nil)) do
                {% if required %}
                  record.{{ name.id }}(&stream).as(Message?) || raise NoReply.new("#{T}" + {{ "#" + name + " returned no Message" }})
                {% else %}
                  record.{{ name.id }}(&stream).as(Message?)
                {% end %}
              end,
            {% else %}
              nil,
            {% end %}
          {% end %}
          run_tools: {% if plain["run_tools"] %} -> { record.run_tools; nil }, {% else %} nil, {% end %}
          compact: {% if plain["compact"] %}
            ->(instructions : String?, model : String | Model | Nil) do
              {% if takes_options %}
                record.compact(instructions: instructions, model: model).as(Message?)
              {% else %}
                unless instructions.nil? && model.nil?
                  raise ArgumentError.new("#{T}" + "#compact takes no instructions: or model:")
                end
                record.compact.as(Message?)
              {% end %}
            end,
          {% else %}
            nil,
          {% end %}
          count_tokens: {% if plain["count_tokens"] %}
            ->(message : String?) { record.count_tokens(message).to_i64 },
          {% else %}
            nil,
          {% end %}
          with_file_store: {% if store %}
            ->(inline_limit : Int32 | Bool, tools : Array(String)) do
              record.with_file_store(inline_limit: inline_limit, tools: tools)
              nil
            end,
          {% else %}
            nil,
          {% end %}
          context: {% if plain["context"] %} -> { record.context.as?(Context) }, {% else %} nil, {% end %}
          defer_context: {% if streaming["defer_context"] %}
            ->(block : Proc(Nil)) { record.defer_context { block.call }; nil },
          {% else %}
            nil,
          {% end %}
          discard_deferred_context: {% if plain["discard_deferred_context"] %}
            -> { record.discard_deferred_context; nil },
          {% else %}
            nil,
          {% end %}
          waiting: {% if plain["waiting?"] %} -> { record.waiting? == true }, {% else %} nil, {% end %}
          pending_questions: {% if plain["pending_questions"] %}
            -> { record.pending_questions.as(Array(Question)) },
          {% else %}
            nil,
          {% end %}
          answer: {% if plain["answer"] %}
            ->(question : Question | String, value : JSON::Any?, values : Hash(String, JSON::Any)) do
              record.answer(question, value, values)
              nil
            end,
          {% else %}
            nil,
          {% end %}
          decline: {% if plain["decline"] %}
            ->(question : Question | ToolCall | String, note : JSON::Any?) { record.decline(question, note); nil },
          {% else %}
            nil,
          {% end %}
          approve: {% if plain["approve"] %}
            ->(question : Question | ToolCall | String, remember : Bool, arguments : Hash(String, JSON::Any)?) do
              record.approve(question, remember: remember, arguments: arguments)
              nil
            end,
          {% else %}
            nil,
          {% end %}
        ))
        {% end %}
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

      # The context the record builds its chat with, or nil, also for a
      # record without a `context`.
      def context : Context?
        @procs.context.try(&.call)
      end

      # Has the record call the block once, before it resolves its model,
      # when it answers `defer_context`; does nothing otherwise.
      #
      # :nodoc:
      def defer_context(&block : -> _) : Nil
        @procs.defer_context.try(&.call(-> { block.call; nil }))
      end

      # Drops a block `defer_context` gave the record.
      #
      # :nodoc:
      def discard_deferred_context : Nil
        @procs.discard_deferred_context.try(&.call)
      end

      # The record's `waiting?`, or `to_llm.waiting?` for a record without
      # one.
      def waiting? : Bool
        operation = @procs.waiting
        operation ? operation.call : to_llm.waiting?
      end

      # The record's `pending_questions`, or `to_llm.pending_questions` for a
      # record without one.
      def pending_questions : Array(Question)
        operation = @procs.pending_questions
        operation ? operation.call : to_llm.pending_questions
      end

      # The record's `answer`, or `to_llm.answer` for a record without one.
      def answer(question : Question | String, value : JSON::Any?, values : Hash(String, JSON::Any)) : Nil
        if operation = @procs.answer
          operation.call(question, value, values)
        else
          to_llm.answer(question, value, values)
          nil
        end
      end

      # The record's `decline`, or `to_llm.decline` for a record without one.
      def decline(question : Question | ToolCall | String, note = nil) : Nil
        given = note.nil? ? nil : Support::JSONValue.any(note)
        if operation = @procs.decline
          operation.call(question, given)
        else
          to_llm.decline(question, given)
          nil
        end
      end

      # The record's `approve`, or `to_llm.approve` for a record without one.
      def approve(question : Question | ToolCall | String, *, remember : Bool = false,
                  arguments : Hash(String, JSON::Any)? = nil) : Nil
        if operation = @procs.approve
          operation.call(question, remember, arguments)
        else
          to_llm.approve(question, remember: remember, arguments: arguments)
          nil
        end
      end

      # The record's `ask`, or `to_llm.ask` for a record without one.
      def ask(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Message
        if operation = @procs.ask
          operation.call(message, QueuedMessage.keep(attachments))
        else
          to_llm.ask(message, with: attachments)
        end
      end

      # :ditto:
      def ask(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil, &block : CrystalLLM::Chunk ->) : Message
        if operation = @procs.ask_stream
          operation.call(message, QueuedMessage.keep(attachments), block)
        else
          to_llm.ask(message, with: attachments, &block)
        end
      end

      # The record's `say`, or `to_llm.say` for a record without one.
      def say(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Message
        if operation = @procs.say
          operation.call(message, QueuedMessage.keep(attachments))
        else
          to_llm.say(message, with: attachments)
        end
      end

      # :ditto:
      def say(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil, &block : CrystalLLM::Chunk ->) : Message
        if operation = @procs.say_stream
          operation.call(message, QueuedMessage.keep(attachments), block)
        else
          to_llm.say(message, with: attachments, &block)
        end
      end

      # The record's `ask_later`, or `to_llm.ask_later` for a record without
      # one.
      def ask_later(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Nil
        if operation = @procs.ask_later
          operation.call(message, QueuedMessage.keep(attachments))
        else
          to_llm.ask_later(message, with: attachments)
          nil
        end
      end

      # The record's `complete`, or `to_llm.complete` for a record without
      # one.
      def complete : Message?
        if operation = @procs.complete
          operation.call
        else
          to_llm.complete
        end
      end

      # :ditto:
      def complete(&block : CrystalLLM::Chunk ->) : Message?
        if operation = @procs.complete_stream
          operation.call(block)
        else
          to_llm.complete(&block)
        end
      end

      # The record's `generate`, or `to_llm.generate` for a record without
      # one. Raises NoReply when the record's returns nil.
      def generate : Message
        if operation = @procs.generate
          operation.call
        else
          to_llm.generate
        end
      end

      # :ditto:
      def generate(&block : CrystalLLM::Chunk ->) : Message
        if operation = @procs.generate_stream
          operation.call(block)
        else
          to_llm.generate(&block)
        end
      end

      # The record's `run_tools`, or `to_llm.run_tools` for a record without
      # one.
      def run_tools : Nil
        if operation = @procs.run_tools
          operation.call
        else
          to_llm.run_tools
          nil
        end
      end

      # The record's `step`, or `to_llm.step` for a record without one.
      def step : Message?
        if operation = @procs.step
          operation.call
        else
          to_llm.step
        end
      end

      # :ditto:
      def step(&block : CrystalLLM::Chunk ->) : Message?
        if operation = @procs.step_stream
          operation.call(block)
        else
          to_llm.step(&block)
        end
      end

      # The record's `compact`, or `to_llm.compact` for a record without
      # one. Returns nil when there was nothing to compact.
      def compact(*, instructions : String? = nil, model : String | Model | Nil = nil) : Message?
        if operation = @procs.compact
          operation.call(instructions, model)
        else
          to_llm.compact(instructions: instructions, model: model)
        end
      end

      # The record's `count_tokens`, or `to_llm.count_tokens` for a record
      # without one.
      def count_tokens(message : String? = nil) : Int64
        if operation = @procs.count_tokens
          operation.call(message)
        else
          to_llm.count_tokens(message)
        end
      end

      # Gives the record's chat its default store: the record's
      # `with_file_store` without a store, or `to_llm.with_file_store` (a
      # new `FileStore::Memory`) for a record without one.
      def with_file_store(*, inline_limit : Int32 | Bool, tools : Array(String)) : Nil
        if operation = @procs.with_file_store
          operation.call(inline_limit, tools)
        else
          to_llm.with_file_store(inline_limit: inline_limit, tools: tools)
          nil
        end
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

      def initialize(@declared : String, @create : Proc(Hash(String, ChatOption), Bool, Proc(RecordHandle, Nil), RecordHandle),
                     @find : Proc(String | Int64, RecordHandle), @matches : Proc(ChatRecord, Bool))
      end

      def self.for(declared : String, klass : T.class) : ChatClass forall T
        create = ->(options : Hash(String, ChatOption), bang : Bool, prepare : Proc(RecordHandle, Nil)) do
          record = bang ? create_with_bang(klass, options, prepare) : create_without_bang(klass, options, prepare)
          RecordHandle.for(record)
        end
        find = ->(id : String | Int64) { RecordHandle.for(klass.find(id)) }
        new(declared, create, find, ->(record : ChatRecord) { record.is_a?(T) })
      end

      # Calls the `create` or `create!` of *klass*, and gives *prepare* the
      # record before it is saved when that takes a block.
      {% for helper, name in {create_without_bang: "create", create_with_bang: "create!"} %}
        private def self.{{ helper }}(klass : T.class, options : Hash(String, ChatOption),
                                      prepare : Proc(RecordHandle, Nil)) : T forall T
          \{% begin %}
            \{% methods = ([T] + T.ancestors).reduce([] of Nil) { |all, type| all + type.class.methods }.select(&.name.stringify.==({{ name }})) %}
            \{% takes_block = methods.any?(&.accepts_block?) %}
            \{% takes_context = methods.any?(&.args.any?(&.name.stringify.==("context"))) %}
            model = options["model"]?
            model = model.id if model.is_a?(Model)
            context = options["context"]?.as?(Context)
            \{% unless takes_context %}
              raise ArgumentError.new("#{T}.{{ name.id }} takes no context:") if context
            \{% end %}
            klass.{{ name.id }}(model: model.as?(String), provider: options["provider"]?.as?(String),
              protocol: options["protocol"]?.as?(String), assume_model_exists: options["assume_model_exists"]? == true,
              \{% if takes_context %} context: context, \{% end %}
            ) \{% if takes_block %} { |record| prepare.call(RecordHandle.for(record)) } \{% end %}
          \{% end %}
        end
      {% end %}

      # Creates a record with *options*. The block receives a handle over it
      # before it is saved, when the class's `create` takes a block.
      def create(options : Hash(String, ChatOption), *, bang : Bool, &prepare : RecordHandle ->) : RecordHandle
        @create.call(options, bang, prepare)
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
