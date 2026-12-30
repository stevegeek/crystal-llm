# ported from lib/ruby_llm/chat.rb @ ruby_llm 2.3.0
require "big"
require "json"
require "./chat/agent_run"
require "./chat/background_calls"
require "./chat/code_tools"
require "./chat/compaction"
require "./chat/context_budget"
require "./chat/file_references"
require "./chat/message_queue"
require "./chat/output_validation"
require "./chat/ownership"
require "./chat/rescuable"
require "./chat/run"
require "./chat/timing"
require "./chat/tool_call_ids"
require "./chat/tool_call_state"
require "./chat/tool_concurrency"
require "./chat/tool_search"
require "./chat/tool_sequences"
require "./support/spell_checker"
require "./tools/wait"

module CrystalLLM
  # A Chat is a conversation with an AI model. It holds the messages
  # exchanged so far, the tools the model may call, and the settings applied
  # to each request. `CrystalLLM.chat` is the usual way to create one.
  #
  #     chat = CrystalLLM.chat
  #     chat.ask "What's the best way to learn Crystal?"
  #
  # Configuration methods return `self`, so calls chain:
  #
  #     chat = CrystalLLM.chat(model: "claude-sonnet-5")
  #     chat.with_instructions("Be terse.").with_tools(Weather)
  #
  # `ask` runs the conversation loop, executing tools until the model answers
  # or a call waits on a person. `ask_later`, `generate`, `run_tools`, and
  # `step` expose individual operations. Answer what a paused call asks, an
  # approval included (see `pending_questions`), then `complete` carries it
  # on. `queue` adds a message from anywhere, even while the loop runs, and
  # the loop takes it between two moves.
  #
  # Read the conversation through `messages`.
  #
  # Divergences from ruby_llm (see PORTING.md, "Chat"):
  #
  # - Names that ruby_llm keeps as Symbols are Strings: tool names (the keys
  #   of `tools`), the tool choice, roles, and the keys of every options
  #   Hash, which is a `Hash(String, JSON::Any)`.
  # - A streaming block is declared: `chat.ask("Hi") { |chunk| ... }` and
  #   `chat.ask("Hi")` are two overloads.
  # - A callback block receives its arguments as block parameters, the
  #   `around_*` callbacks included: `around_tool_call { |tool_call, run|
  #   run.call }`, `around_join { |queued, join| join.call }`.
  # - `with_tool_options` takes keywords, so an unknown option does not
  #   compile (ruby_llm raises ArgumentError).
  # - `with_schema` takes a JSON Schema in braces, not as bare keywords.
  # - A tool call past its timeout stops where it next checks for a
  #   cancellation, since Crystal cannot raise in a running fiber. The chat
  #   goes on without a call that never checks (`Tool.timeout`).
  # - The modules ruby_llm prepends (`AgentRun`, `Rescuable`, `Ownership`)
  #   are included, and each operation runs inside their wrappers.
  class Chat
    include Support::Inspectable
    include Support::DeprecatedEnumerable(Message)
    include Message::Conversation
    include Question::Conversation
    include CodeTools
    include ToolSearch
    include ToolSequences
    include BackgroundCalls
    include OutputValidation
    include AgentRun
    include Rescuable
    include Ownership

    # The provider-neutral options `with_compaction` accepts.
    COMPACTION_OPTIONS = %w[at instructions pause_after model]

    private THINKING_OPTIONS  = %w[effort budget display]
    private TOOL_CHOICE_MODES = %w[auto none required]

    # How long a tool call past its timeout gets to stop at a checkpoint.
    private TIMEOUT_GRACE = 0.2.seconds

    private UNFINISHED_TOOL_RESULT = %({"error":"The tool call did not finish."})

    # What a tool call that waits, on an answer or a Task, comes to instead
    # of a result.
    #
    # :nodoc:
    class Paused
      INSTANCE = new
    end

    # :nodoc:
    PAUSED = Paused::INSTANCE

    # What running a tool call comes to: its result, or `PAUSED`. A Task the
    # tool returned pauses the call, so it is never an outcome.
    alias ToolOutcome = Tool::Content | Tool::Halt | Tool::BackgroundResult | Paused

    # Whether a message with *role* and *finish_reason* may be a placeholder
    # a stopped run left, before what it carries is read.
    #
    # :nodoc:
    def self.placeholder_shape?(role : String, finish_reason : String?) : Bool
      role == "assistant" && finish_reason.nil?
    end

    # Marks an option of `with_tool_options` that was not given.
    #
    # :nodoc:
    struct Omitted
    end

    # Not a `CrystalLLM::Error`, which a record takes for a failed request
    # and answers by removing the round.
    #
    # :nodoc:
    class StalledToolRound < Exception; end

    # What an `around_join` callback calls to add the queued message to the
    # conversation. `call` returns the user Message, or nil when an inner
    # callback withdrew it. A persisted chat's `call` takes attributes for
    # the new record.
    struct Join
      # :nodoc:
      def initialize(@add : Proc(Hash(String, JSON::Any), Message?))
      end

      def call(**attributes) : Message?
        @add.call(Support::JSONValue.object(**attributes))
      end

      def call(attributes : Hash(String, JSON::Any)) : Message?
        @add.call(attributes)
      end
    end

    # The callbacks registered on a chat, by kind, in registration order.
    #
    # :nodoc:
    class Callbacks
      # Runs an `around_tool_call` block. It returns how to read what the
      # block returned, since that only answers a call whose tool never ran.
      alias AroundToolCall = Proc(ToolCall, Proc(ToolOutcome), Proc(ToolOutcome?))

      HOOKS = %w[before_message after_message around_join before_tool_call around_tool_call after_tool_result
        after_tool_progress after_file_write before_fallback after_fallback before_request unsupported_attachment]

      getter before_message = [] of Proc(Nil)
      getter after_message = [] of Proc(Message, Nil)
      getter around_join = [] of Proc(QueuedMessage, Join, Nil)
      getter before_tool_call = [] of Proc(ToolCall, Nil)
      getter around_tool_call = [] of AroundToolCall
      getter after_tool_result = [] of Proc(Tool::Content, Nil)
      getter after_tool_progress = [] of Proc(ToolCall, Progress, Nil)
      getter after_file_write = [] of Proc(StoredFile, Nil)
      getter before_fallback = [] of Proc(Fallback, Nil)
      getter after_fallback = [] of Proc(Fallback, Nil)
      getter before_request = [] of Protocol::BeforeRequest
      getter unsupported_attachment = [] of Protocol::UnsupportedAttachmentHandler

      def dup : Callbacks
        copy = Callbacks.new
        {% for hook in HOOKS %}
          copy.{{ hook.id }}.concat({{ hook.id }})
        {% end %}
        copy
      end

      # What tells the blocks of *hook* apart: a block that closes over
      # something has closure data of its own.
      def closures(hook : String) : Array(Void*)
        {% begin %}
          case hook
            {% for name in HOOKS %}
              when {{ name }} then {{ name.id }}.map(&.closure_data)
            {% end %}
          else raise ArgumentError.new("Unknown callback: #{hook}")
          end
        {% end %}
      end

      # Puts the last block of *hook* in place of the one at *index*.
      def move_last(hook : String, index : Int32) : Nil
        {% for name in HOOKS %}
          if hook == {{ name }}
            block = {{ name.id }}.pop
            {{ name.id }}[index] = block
          end
        {% end %}
      end

      # Takes each of *blocks*, given by hook, out once.
      def remove(blocks : Array({String, Void*, Void*})) : Nil
        {% for name in HOOKS %}
          {{ name.id }}.reject! do |block|
            blocks.includes?({ {{ name }}, block.pointer, block.closure_data })
          end
        {% end %}
      end
    end

    # The Model the chat sends requests to.
    getter model : Model

    # Returns the id of the Model the chat sends requests to.
    #
    #     chat.model_id # => "gpt-6-luna"
    def model_id : String
      model.id
    end

    # The Provider instance handling requests for the current model.
    getter provider : Provider

    # The Message objects exchanged so far, including system instructions.
    getter messages : Array(Message)

    # The MCP servers connected with `with_mcp`, readable by name:
    # `chat.mcp.linear`.
    getter mcp : MCP::Collection

    # The provider tools enabled with `with_provider_tools`, as an array of
    # normalized entry Hashes.
    getter provider_tools : Array(Tools::ProviderTools::Entry)

    # Extra request options set with `with_provider_options`, expressed in
    # the provider's request vocabulary.
    getter provider_options : Hash(String, JSON::Any)

    # Extra HTTP headers set with `with_headers`.
    getter headers : Hash(String, String)

    # The sampling temperature set with `with_temperature`, or nil to let
    # the model use its default.
    getter temperature : Float64?

    # The output cap set with `with_max_output_tokens`, or nil.
    getter max_output_tokens : Int64?

    # The normalized structured output schema set with `with_schema`, or nil.
    getter schema : Hash(String, JSON::Any)?

    # The tool concurrency mode, or nil when tools run sequentially.
    getter concurrency : String?

    # The prompt caching options set with `with_caching`, false when
    # explicitly disabled, or nil when not configured.
    getter caching : Hash(String, JSON::Any) | Bool | Nil

    # The context compaction options set with `with_compaction`, false when
    # explicitly disabled, or nil when not configured.
    getter compaction : Hash(String, JSON::Any) | Bool | Nil

    # The shares of the context window set with `with_context_budget`, or
    # else `Configuration#context_budget`. Returns nil when not configured.
    getter context_budget : ContextBudget::Budget?

    # The opaque per-user identifier set with `with_end_user`, or nil.
    getter end_user : String?

    # Whoever the chat's usage is attributed to: the owner set with
    # `with_owner`, or else, for a persisted chat, the record its run names.
    # Returns nil when neither is set.
    def owner : Accounting::Usage::Owner?
      @owner || @run.owner
    end

    # The Fallback models tried in order when generation fails.
    getter fallbacks : Array(Fallback)

    # Whether `with_citations` asked the provider for citations.
    getter citations : Bool

    # The code execution options set with `with_code_execution`, false
    # when explicitly disabled, or nil when not configured.
    getter code_execution : CodeExecution::Options | Bool | Nil = nil

    # The Skill objects given with `with_skills`, empty without skills.
    getter skills : Array(Skill) = [] of Skill

    # The Context this chat sends requests through, or nil for the global
    # configuration.
    getter context : Context?

    # :nodoc:
    getter tool_prefs : Hash(String, JSON::Any)
    # :nodoc:
    getter fallback_errors : Array(Exception.class)
    # :nodoc:
    getter usage_entries : Array(Accounting::Usage::Entry)

    @config : Configuration
    @protocol : String?
    @owner : Accounting::Usage::Owner?
    @thinking : Thinking::Config?
    @tools : Hash(String, Tool)
    @tool_deferrals : Hash(String, Bool)
    @tool_call_cap : Int32?
    @tool_workers : Int32?
    @tool_rounds : Int32?
    @tool_cost : Int32 | Float64 | Nil
    @tool_timeout : Int32 | Float64 | Nil
    @turn_rounds = 0
    @turn_usage_start = 0
    @scoped_callbacks = [] of {String, Void*, Void*}
    @callback_error : Exception? = nil
    @generated_response : Message? = nil
    @provider_refusal : ContextLengthExceededError? = nil
    @compacting = false
    @compaction_warned = false
    @concurrency_chosen = false
    @context_budget_chosen = false
    @context_budget_warned = false
    @drop_unsupported = false
    @answering_fallback = false
    @cancelled = false
    @stand_ins : Array(Fallback)?
    @callbacks : Callbacks
    @attachment_replacements : Hash(Attachment, Attachment?)
    @run : Run
    @tool_call_state : ToolCallState
    @message_queue : Queue?
    @file_references : FileReferences? = nil
    @file_tools = [] of Tool
    @code_execution_tool : CodeExecution? = nil
    @skill_loader : Skill::Loader? = nil

    # Returns the `choice`, `calls`, `concurrency`, `workers`, `rounds`,
    # `cost`, and `timeout` set with `with_tool_options`, with nil for
    # anything left at the default.
    def tool_options : NamedTuple(choice: String?, calls: String | Int32 | Nil, concurrency: String?,
      workers: Int32?, rounds: Int32?, cost: Int32 | Float64 | Nil, timeout: Int32 | Float64 | Nil)
      {choice: tool_choice, calls: tool_prefs["calls"]?.try(&.as_s?) || @tool_call_cap, concurrency: concurrency,
       workers: @tool_workers, rounds: @tool_rounds, cost: @tool_cost, timeout: @tool_timeout}
    end

    # Creates a chat with *model*, or with the configured default model when
    # *model* is nil. Most code calls `CrystalLLM.chat` instead.
    #
    # A model is identified by its name, an optional *provider*, and an
    # optional *protocol*. Pass *provider* to disambiguate models available
    # from several providers, and *protocol* to override the wire protocol
    # the provider would otherwise pick for the model. With
    # `assume_model_exists: true` the registry lookup is skipped, which
    # requires *provider*. Pass a Context as *context* to use its
    # configuration instead of the global one.
    def initialize(*, model : String? = nil, provider : String | Symbol | Nil = nil,
                   protocol : String | Symbol | Nil = nil, assume_model_exists : Bool = false,
                   context : Context? = nil)
      if assume_model_exists && !provider
        raise ArgumentError.new("Provider must be specified if assume_model_exists is true")
      end

      @context = context
      @config = config = context.try(&.config) || CrystalLLM.config
      @model, @provider = Chat.resolve_model(config, model, provider, assume_model_exists)
      @protocol = protocol.try(&.to_s)
      @temperature = nil
      @max_output_tokens = nil
      @messages = [] of Message
      @usage_entries = [] of Accounting::Usage::Entry
      @tools = {} of String => Tool
      @mcp = MCP::Collection.new
      @tool_deferrals = {} of String => Bool
      @mcp_deferrals = {} of String => Bool?
      @provider_tools = [] of Tools::ProviderTools::Entry
      @tool_prefs = {"choice" => JSON::Any.new(nil), "calls" => JSON::Any.new(nil)}
      @concurrency = nil
      @provider_options = {} of String => JSON::Any
      @headers = {} of String => String
      @schema = nil
      @thinking = nil
      @citations = false
      @caching = nil
      @compaction = nil
      @context_budget = config.context_budget
      @end_user = nil
      @owner = nil
      @fallbacks = [] of Fallback
      @fallback_errors = Fallback::DEFAULT_ERRORS
      @callbacks = Callbacks.new
      @attachment_replacements = ({} of Attachment => Attachment?).compare_by_identity
      @run = Run.new
      @tool_call_state = ToolCallState.new
      @message_queue = nil
      @skill_loader = build_skill_loader
      apply_tool_concurrency(nil)
    end

    # Returns an independent copy of the chat, for branching a conversation.
    # The copy starts with the same messages, tools, options, and callbacks,
    # and changes to either chat leave the other alone. `clone` does the
    # same.
    #
    #     branch = chat.dup
    #     branch.ask "What if we used Postgres instead?"
    #     chat.messages.size # unchanged
    #
    # Tool instances and the provider connection are shared. A cancellation
    # or a run in progress stays with the original. The copy starts with the
    # same queued messages in a queue of its own.
    def dup : Chat
      copy = super
      copy.initialize_copy(self)
      copy
    end

    # :ditto:
    def clone : Chat
      dup
    end

    # :nodoc:
    protected def initialize_copy(source : Chat) : Nil
      @messages = @messages.map { |message| coerce_message(message.dup) }
      @usage_entries = @usage_entries.dup
      @tools = @tools.dup
      @mcp = @mcp.dup
      @tool_deferrals = @tool_deferrals.dup
      @mcp_deferrals = @mcp_deferrals.dup
      @tool_prefs = @tool_prefs.dup
      @headers = @headers.dup
      @attachment_replacements = @attachment_replacements.dup
      @tool_call_state = @tool_call_state.dup
      @provider_tools = @provider_tools.map { |entry| Support::Utils.deep_dup(entry) }
      @provider_options = Support::Utils.deep_dup(@provider_options)
      @fallbacks = @fallbacks.dup
      @callbacks = @callbacks.dup
      @callbacks.remove(@scoped_callbacks)
      @scoped_callbacks = [] of {String, Void*, Void*}
      @skills = @skills.dup
      @skill_loader = build_skill_loader
      @local_tool_search = nil
      @wait_tool = nil
      options = @code_execution
      with_code_execution(options) if options.is_a?(CodeExecution::Options)
      if references = @file_references
        with_file_store(references.store, inline_limit: references.inline_limit, tools: references.tools)
      end
      queue = source.message_queue
      @message_queue = queue.is_a?(MessageQueue) ? build_message_queue(queue.to_a) : queue
      @cancelled = false
      @background_polled = false
      copy_rescuable_state
    end

    # Adds *message* as a user message and runs the conversation loop,
    # executing tools until the model answers or a call needs approval.
    # Returns the latest assistant Message; check `waiting?` before treating
    # it as a final answer. Attach files with `with:`. Messages still in the
    # queue (see `queue`) join the conversation first, in order. A given
    # block receives streamed Chunk objects as they arrive.
    #
    # String attachments read local paths or fetch URLs. Only pass trusted,
    # authorized sources; validate user uploads before calling this method.
    # See `Attachment.new`.
    #
    #     chat.ask "What's the best way to learn Crystal?"
    #     chat.ask "What's in this image?", with: "crystal_conf.jpg"
    #     chat.ask "Analyze these files", with: ["diagram.png", "report.pdf"]
    #     chat.ask("Tell me a story") { |chunk| print chunk.content }
    #     chat.ask github.prompt(:code_review, code: diff)
    #
    # An MCP::Prompt given as *message* adds its messages instead, and takes
    # no attachments.
    @[Raises]
    def ask(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Message
      ask_and_complete(message, attachments, nil)
    end

    # :ditto:
    @[Raises]
    def ask(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil,
            &block : CrystalLLM::Chunk ->) : Message
      ask_and_complete(message, attachments, block)
    end

    # :ditto:
    @[Raises]
    def say(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Message
      ask_and_complete(message, attachments, nil)
    end

    # :ditto:
    @[Raises]
    def say(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil,
            &block : CrystalLLM::Chunk ->) : Message
      ask_and_complete(message, attachments, block)
    end

    # Stages *message* as a user message without requesting a completion,
    # leaving the chat ready for `complete`, a single `step`, or a
    # provider-side batch via `CrystalLLM.batch`. Accepts attachments with
    # `with:` like `ask`. Returns `self`.
    #
    #     chats = tickets.map { |ticket| CrystalLLM.chat.ask_later(ticket.body) }
    #     CrystalLLM.batch(chats)
    #
    # Every message still in the queue (see `queue`) joins the conversation
    # first, in order, whether it steers or not.
    #
    # Raises PendingToolCallsError while the last response has unanswered
    # tool calls: finish the round first, recording `approve` or `decline`
    # decisions for calls that require approval.
    @[Raises]
    def ask_later(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : self
      owned do
        rescued_chat do
          end_waits_for_person
          raise_if_pending_tool_calls!
          raise_if_prompt_attachments!(message, attachments)
          take_queued_messages
          if message.is_a?(MCP::Prompt)
            message.messages.each { |prompt_message| add_message(prompt_message) }
          else
            add_message(role: :user, content: message, attachments: attachments)
          end
        end
      end
      self
    end

    # Requests one completion from the model, appends the response to the
    # conversation, and returns it as a Message. Honors the fallbacks
    # configured with `with_fallbacks`. A given block receives streamed
    # Chunk objects. Tool calls in the response are not executed; that is
    # `run_tools`.
    @[Raises]
    def generate : Message
      generate_response(nil)
    end

    # :ditto:
    @[Raises]
    def generate(&block : CrystalLLM::Chunk ->) : Message
      generate_response(block)
    end

    # Executes the tool calls pending in the latest response and appends
    # their result messages, without asking the model to respond. Tool
    # calls that already have results are skipped, so a chat reloaded
    # mid-round resumes with only the remaining tools. Calls whose tool
    # was declared with `Tool.requires_approval` only execute once `approve`
    # records a decision; denied calls receive a structured denial result,
    # and undecided calls stay pending. Does nothing when no tool calls
    # are pending. The chat is then ready for the next `generate`, or the
    # next batch round. Returns `self`.
    @[Raises]
    def run_tools : self
      owned do
        rescued_chat do
          agent_run do
            raise_if_cancelled!

            message = pending_tool_response
            execute_pending_tool_calls(message) if message
            raise_if_cancelled!
          rescue error : CancelledError
            stop_tool_round
            raise error
          end
        end
      end
      self
    end

    # Advances the conversation by one move: runs the pending tool calls
    # if any are unanswered, otherwise generates the next response.
    # Returns the Message that move produced, and nil once there is
    # nothing left to do or the chat is `waiting?`.
    #
    # Unless tool calls are pending, every message in the queue (see
    # `queue`) joins the conversation before the model is asked, whether it
    # steers or not.
    @[Raises]
    def step : Message?
      take_step(nil)
    end

    # :ditto:
    @[Raises]
    def step(&block : CrystalLLM::Chunk ->) : Message?
      take_step(block)
    end

    # Runs the conversation loop until `complete?` or `waiting?` is true.
    # Returns the last conversation Message, or nil for an empty chat.
    # While the chat is `waiting?`, returns the assistant Message that holds
    # the pending tool calls, even after other tools in the round have run.
    # Used after `ask_later`; `ask` calls `complete` for you.
    #
    # When a pending tool call requires approval and no decision has been
    # recorded, or waits on input for an MCP server, the loop pauses. Record
    # `approve`, `answer`, or `decline` decisions, then call `complete` again
    # to continue. A tool call that returns a Task pauses the loop too, and
    # each `complete` resumes it once with `Tool#resume`, without waiting, and
    # continues once it has a result. For an MCP tool, that checks on its
    # MCP::Task.
    #
    # A turn starts once a question is in place. When the model has
    # answered the last one, every message in the queue joins first, in
    # order, and starts the next turn. Within a turn, only messages that
    # steer join, after each round of tool results and after the answer,
    # so the turn goes on until the model has answered them. Messages
    # queued with `steer: false` wait for the turn to end. A `complete` on
    # an unanswered chat, such as one after `ask_later`, a retry, or a pause
    # for an approval, continues that turn: only messages that steer join.
    # See `queue`.
    @[Raises]
    def complete : Message?
      complete_turn(nil)
    end

    # :ditto:
    @[Raises]
    def complete(&block : CrystalLLM::Chunk ->) : Message?
      complete_turn(block)
    end

    # Runs the loop like `complete`. With `steering_only: true` the loop
    # goes on with the turn that is running, so messages queued with
    # `steer: false` stay queued. With `recount: false` the *rounds* and
    # *cost* limits keep counting from the run before, for a record that
    # goes on with the same `complete`.
    #
    # :nodoc:
    def continue_turn(*, steering_only : Bool = true, recount : Bool = true,
                      on_chunk : Protocol::ChunkHandler? = nil) : Message?
      if recount
        @turn_rounds = 0
        @turn_usage_start = usage_entries.size
      end
      previous = last_conversation_message
      paused = within_run do
        paused_on(compact_when_due(before_answer: true)) ||
          answer_with_steering(steering_only, on_chunk) || answer_until_valid(previous, on_chunk)
      end
      stop_waiting
      @cancelled = false
      paused || turn_result
    end

    # Returns whether the chat has no pending response or tool execution:
    # nothing is staged, the model answered without requesting tools, or a
    # tool ended the turn with `Tool#halt` once its round finished, no
    # queued message steers the turn, and no call to a `Tool.background`
    # tool still runs. Messages queued with `steer: false` don't count, so
    # the chat is complete while they wait for the next `complete`.
    @[Raises]
    def complete? : Bool
      settled?(true) && background_calls.empty?
    end

    # Adds *message* to the queue: a user message that waits outside the
    # conversation until the loop takes it. Call it at any time, from any
    # fiber, even while `complete` runs in another one. Attach files with
    # `with:`, as with `ask`. Returns the QueuedMessage.
    #
    #     chat.queue "Use the EU file instead"
    #     chat.queue "Then email it to me", steer: false
    #     chat.queue "Check this one too", with: "q3.pdf", sender: current_user
    #
    # A message that steers, the default, joins the turn that is running:
    # after the next round of tool results, or once the model finishes its
    # answer, which then goes on to answer it too. Pass `steer: false` to
    # wait for the turn to end instead: `complete` returns, the chat is
    # `complete?`, and the next `ask`, `ask_later`, or `complete` on the
    # answered chat takes the message, as does a `step` with no tool calls
    # pending. Steering messages can join before waiting ones queued
    # earlier. Messages that join together become separate user messages,
    # oldest first.
    #
    # Nothing is taken while the chat is `waiting?`, and `cancel` leaves the
    # queue as it is. Queueing never runs the loop: when nothing is running,
    # call `complete`. *sender*, whoever queued the message, is stored with
    # it and handed back without CrystalLLM interpreting it.
    def queue(message : String? = nil, *, with attachments = nil, steer : Bool = true,
              sender : QueuedMessage::Sender? = nil) : QueuedMessage
      message_queue.push(content: message, attachments: attachments, steer: steer, sender: sender)
    end

    # Returns the messages waiting in the queue, as QueuedMessage objects,
    # oldest first.
    def queued_messages : Array(QueuedMessage)
      message_queue.to_a
    end

    # Takes *queued*, a QueuedMessage or its id, out of the queue before the
    # loop takes it. Returns true, or false when it is no longer queued: the
    # loop took it into the conversation, or it was withdrawn already.
    # `QueuedMessage#withdraw` does the same from the message.
    #
    #     chat.withdraw(queued) # => true
    def withdraw(queued : QueuedMessage | String) : Bool
      !message_queue.delete(queued).nil?
    end

    # Adds every queued message to the conversation, without asking the
    # model, and returns the user Message objects they became, oldest
    # first. Each message joins through `around_join` and runs
    # `after_message`, whether it steers or not.
    #
    #     chat.queue "Use the EU file"
    #     chat.queue "Then email it to me", steer: false
    #     chat.join_queued_messages.map(&.content) # => ["Use the EU file", "Then email it to me"]
    #
    # Raises PendingToolCallsError while the last response has unanswered
    # tool calls, as `ask_later` does.
    def join_queued_messages : Array(Message)
      raise_if_pending_tool_calls!
      take_queued_messages
    end

    # Adds every queued message to the conversation, or with
    # `steering_only: true` only those that steer, and runs `after_message`
    # for each one that joined. Returns the joined messages.
    #
    # :nodoc:
    def take_queued_messages(*, steering_only : Bool = false) : Array(Message)
      joined = [] of Message
      message_queue.take(steering_only: steering_only) do |message, _queued|
        next unless message

        joined << message
        run_after_message(messages.last)
      end
      joined
    end

    # Runs the `around_join` callbacks for *queued*, outermost first, around
    # the given block, which adds the message with the attributes the
    # callbacks pass to `join`. Returns the message, or nil when a callback
    # withdrew it. Takes the message back out of the conversation when a
    # callback raises.
    #
    # :nodoc:
    def run_around_join(queued : QueuedMessage, &add : Hash(String, JSON::Any) -> Message?) : Message?
      joined = nil.as(Message?)
      earlier = messages.dup
      begin
        chain = Proc(Hash(String, JSON::Any), Nil).new do |attributes|
          joined ||= add.call(attributes)
          nil
        end
        @callbacks.around_join.reverse_each do |callback|
          inner = chain
          chain = Proc(Hash(String, JSON::Any), Nil).new do |outer|
            join = Join.new(Proc(Hash(String, JSON::Any), Message?).new do |attributes|
              inner.call(outer.merge(attributes))
              joined
            end)
            callback.call(queued, join)
            nil
          end
        end
        chain.call({} of String => JSON::Any)
        joined
      rescue error : Exception
        @messages.select! { |message| earlier.any?(&.same?(message)) }
        raise error
      end
    end

    # Records approval for *tool_call*, the approval Question from
    # `pending_questions`, its ToolCall, or its id, so the next `complete` or
    # `run_tools` executes a local tool or records permission for the
    # provider to execute a remote tool on the next request. Returns `self`.
    # `Question#approve` does the same.
    #
    #     chat.approve(tool_call)
    #     chat.complete
    #
    # With `remember: true`, later calls to the same tool run without asking
    # for the rest of the chat.
    #
    #     chat.approve(tool_call, remember: true)
    #
    # With *arguments*, the tool runs with that Hash in place of the
    # arguments the model gave, and the call's result tells the model which
    # arguments were approved. The model's call stays as it made it.
    #
    #     chat.approve(tool_call, arguments: tool_call.arguments.merge({"amount" => JSON::Any.new(50)}))
    #
    # Approving a call that already has a result remembers nothing and
    # changes no arguments. Approving again without *arguments* runs the
    # model's, unless the call already started: it keeps the arguments it
    # started with.
    #
    # A `run_code` call that asks for another sandbox is approved one call
    # at a time: passing `remember: true` for it raises ArgumentError, and
    # the approval never applies to another call. Raises ArgumentError for
    # a Question that is not an approval, and for *arguments* on a
    # `ToolCall#remote?` call, which the provider runs as the model gave it.
    def approve(question : Question | ToolCall | String, *, remember : Bool = false, arguments = nil) : self
      given = ToolCallState.arguments_hash(arguments)
      nested = program_approval(question)
      return approve_program_call(question, nested, remember: remember, arguments: given) if nested

      call = Question.decided_call(question, "answer")
      raise ArgumentError.new("This approval has no tool call.") if call.nil?

      name = remember ? remembered_tool_identity(call) : nil
      given = approvable_arguments(call, given)
      record_tool_call_decision(call, true)
      return self if tool_call_answered?(call)

      @tool_call_state.remember(name) if name
      record_approved_arguments(call, given)
      question.respond(Question::ACCEPTED) if question.is_a?(Question)
      self
    end

    # Returns whether the conversation can't continue until something
    # outside it happens: every remaining pending tool call waits on an
    # answer to a question, a Task, or a run in another process, or the
    # model answered while a call to a `Tool.background` tool runs.
    # `complete` stops here, and `pending_questions` and `pending_tasks`
    # tell what it waits on. Stop a loop you drive with `step` here too:
    #
    #     until chat.complete? || chat.waiting?
    #       chat.step
    #     end
    def waiting? : Bool
      response = pending_tool_response
      return background_waiting? unless response

      pending = pending_tool_calls(response)
      !pending.empty? && pending.all? do |tool_call|
        approval_pending?(tool_call) || paused?(tool_call) ||
          running_elsewhere?(tool_call) || sequence_blocked?(tool_call) || exclusive_blocked?(tool_call)
      end
    end

    # Returns the questions the conversation waits on a person to answer,
    # as Question objects, in the order the model made their calls: the
    # approvals of tools declared with `Tool.requires_approval`, which ask
    # before the tool runs, and the questions tools ask with `Tool#ask`.
    # Empty when nothing waits on a person.
    #
    #     chat.ask "Book me a flight to Lisbon"
    #     question = chat.pending_questions.first
    #     question.message         # => "Window or aisle?", or nil for an approval
    #     question.answer "window" # as the person chose; approve or decline an approval
    #     chat.complete
    #
    #     chat.pending_questions.select(&.approval?).each { |question| puts question.tool_call.try(&.name) }
    #
    # `complete` carries each call on once nothing it asked waits for an
    # answer. Calls that need no answer still run before the loop pauses.
    # Consults each pending tool's approval resolver when one is declared,
    # so resolvers must be idempotent reads.
    def pending_questions : Array(Question)
      pending = pending_tool_response.try { |response| pending_tool_calls(response).values } || [] of ToolCall
      questions = [] of Question
      in_call_order(background_calls + pending).each do |tool_call|
        if pending.any?(&.same?(tool_call)) && approval_pending?(tool_call)
          questions << Question.approval(tool_call, chat: self)
        else
          questions.concat(unanswered_questions(tool_call))
        end
      end
      questions
    end

    # Answers *question*, a Question from `pending_questions` or its id, as
    # `Question#answer` describes, and returns `self`. Answering an approval
    # approves its call. A question already answered, or one whose call has
    # finished, stays as it is, so a form sent twice is safe, and of two
    # answers to one approval at once, the first stands. `approve` instead
    # records a decision whatever came before.
    #
    #     chat.answer(question, "window")
    #     chat.answer(params["question_id"], params["answer"])
    #     chat.complete
    #
    # Raises ArgumentError for a question the chat never asked, and for an
    # answer the question can't take.
    def answer(question : Question | String, value = nil, **values) : self
      given = value.nil? ? nil : Support::JSONValue.any(value)
      answer(question, given, Support::JSONValue.object(**values))
    end

    # The form `Question#answer` calls, with the answer as JSON values.
    #
    # :nodoc:
    def answer(question : Question | String, value : JSON::Any?, values : Hash(String, JSON::Any)) : self
      pending = pending_question(question)
      return self unless pending

      response = pending.response_to(value, values)
      return self unless settle_question(pending, response)

      question.respond(response) if question.is_a?(Question)
      self
    end

    # Declines *question*, a Question from `pending_questions`, its id, or
    # the ToolCall of an approval, and returns `self`. A declined approval's
    # call doesn't run: the next `complete` or `run_tools` gives the model a
    # refusal instead, or sends one for a remote tool on the next request,
    # unless another decision came first, also once the chat no longer
    # offers the call's tool. A tool that asked gets nil from `Tool#ask`. A
    # *note* tells the model why: it is the declined approval's result in
    # place of the plain refusal, and it follows the result of a tool whose
    # question was declined. A Hash *note* is the declined approval's whole
    # result, as given, and follows a tool's result as JSON. A blank note
    # counts as none. A question already answered, or one whose call has
    # finished, stays as it is.
    #
    #     chat.decline(question)
    #     chat.decline(params["question_id"], "The order shipped already")
    #     chat.complete
    #
    # Raises ArgumentError for a question the chat never asked.
    def decline(question : Question | ToolCall | String, note = nil) : self
      pending = pending_question(question)
      response = Question.declined(note)
      return self unless pending && settle_question(pending, response)

      question.respond(response) if question.is_a?(Question)
      self
    end

    # Returns whether the message being recorded holds compacted context,
    # so a record made for it before it arrives can be marked as one.
    #
    # :nodoc:
    def compacting? : Bool
      @compacting
    end

    # Returns the ids among *tool_call_ids* of the calls a person declined.
    #
    # :nodoc:
    def denied_tool_call_ids(tool_call_ids : Enumerable(String?)) : Array(String?)
      wanted = tool_call_ids.to_set
      calls = messages.flat_map { |message| message.tool_calls.values.select { |call| wanted.includes?(call.id) } }
      @tool_call_state.denied_ids(calls)
    end

    # Returns whether *tool_call* requires approval and has no recorded
    # decision.
    #
    # :nodoc:
    def approval_pending?(tool_call : ToolCall) : Bool
      return false if tool_call.malformed_arguments? || skipped_result(tool_call) || capped_tool_call?(tool_call)
      return approval_decision(nil, tool_call).nil? if tool_call.remote?

      tool = tool_for(tool_call)
      return false unless tool && tool.requires_approval?(effective_tool_call(tool_call))

      approval_decision(tool, tool_call).nil?
    end

    # Returns the Task objects that tool calls wait on, as they were when the
    # chat last checked, with an MCP::Task for each MCP tool call, and the
    # tasks of calls that run in the background (see `Tool.background`).
    # `Task#refresh` checks on one without resuming the chat; `complete`
    # resumes every call with `Tool#resume`.
    #
    #     chat.pending_tasks.each { |task| puts "#{task.tool_call.try(&.name)}: #{task.status_message}" }
    #
    # A task that is `Task#input_required?` waits on a person, as the
    # questions in `pending_questions` do, so there is no point in checking on
    # it before they act:
    #
    #     notify(chat.owner) if !chat.pending_questions.empty? || chat.pending_tasks.any?(&.input_required?)
    #
    # Check on the others after their `Task#poll_interval`:
    #
    #     sleep (chat.pending_tasks.first.poll_interval || 1).seconds
    #     chat.complete
    def pending_tasks : Array(Task)
      (pending_task_states + background_task_states).map { |tool_call, state| task_for(tool_call, state) }
    end

    # Cancels the current in-flight chat operation. Every cancellation
    # checkpoint raises CancelledError until the operation ends, so tool
    # calls running concurrently all stop, and the flag is cleared then so
    # the chat can be reused. Tool calls left without a result are closed as
    # unfinished, so the next `ask` can go on and no tool runs twice. A tool
    # that already returned keeps its result. The text a cancelled stream
    # showed stays as a reply that is `Message#cancelled?`. A chat that a
    # running tool uses, such as its agent's, stops at its next checkpoint
    # too.
    def cancel : self
      @cancelled = true
      self
    end

    # Returns whether this in-memory chat has been marked for cancellation.
    def cancelled? : Bool
      @cancelled
    end

    # Sets the system instructions for the conversation, replacing any
    # existing system messages. With `append: true` the instructions are
    # added alongside the existing ones. With `cache_until_here: true` the
    # instruction becomes an explicit prompt cache boundary; pass
    # `cache_until_here: {ttl: "1h"}` to give that boundary its own
    # lifetime, as `Message#cache_until_here` describes. Pass nil to remove
    # all system instructions. Returns `self`.
    #
    #     chat.with_instructions "You are a helpful Crystal tutor."
    #     chat.with_instructions "Use exactly one short paragraph.", append: true
    #     chat.with_instructions policy, cache_until_here: {ttl: "1h"}
    #     chat.with_instructions nil
    def with_instructions(instructions : String?, *, append : Bool = false, cache_until_here = false) : self
      boundary = cache_until_here == false ? nil : Message.cache_boundary_options(cache_until_here)
      @messages.reject! { |message| message.role == "system" } unless append
      return self if instructions.nil?

      message = Message.new(role: :system, content: instructions)
      message.cache_until_here(**boundary) if boundary
      @messages.insert(unfinished?(@messages.last?) ? -2 : -1, message)
      self
    end

    # Registers *tools*, each a Tool class or instance, for the model to
    # call. Configure how the model uses them with `with_tool_options`.
    # Pass nil to remove all registered tools. Returns `self`.
    #
    #     chat.with_tools(Weather, Search)
    #     chat.with_tools(Weather).with_tool_options(choice: :required)
    #
    # Pass `defer: true` to keep the tools' definitions out of the model's
    # context until the provider's tool search loads the ones it needs, or
    # `defer: false` to offer a tool declared with `Tool.defer` up front.
    # See `deferred_tools`.
    #
    #     chat.with_tools(*Catalog.tools, defer: true)
    #
    # A namespaced tool is registered under its namespace and name joined,
    # as in "crm_customer_lookup". Raises ArgumentError when that key
    # belongs to another tool, or when a tool's `tool_name` is empty.
    #
    # To replace the registered tools, clear them first:
    #
    #     chat.with_tools(nil).with_tools(NewTool)
    #
    # Divergence: a Tool class is instantiated where it is given, so give
    # classes as arguments of their own (`with_tools(Weather, Search)`) and
    # instances in an Array.
    def with_tools(*tools, defer : Bool? = nil) : self
      count = 0
      only_nil = false
      tools.each do |tool|
        count += 1
        only_nil = tool.nil?
      end
      if count == 1 && only_nil
        @tools.clear
        @tool_deferrals.clear
      end
      register_each_tool(tools, defer)
      self
    end

    # Returns the tools the model can call, as a Hash of tool names to Tool
    # instances: those registered with `with_tools`, and the file tools of
    # `with_file_store`.
    #
    # A namespaced tool's key joins its namespace and name, as in
    # "crm_customer_lookup". Raises ArgumentError when two tools share a
    # key.
    #
    # The tools of the MCP servers connected with `with_mcp` are there too,
    # but not MCP tools only the UI of an MCP App may call; see
    # `MCP::Tool#visibility`.
    #
    # With `with_code_execution`, the `run_code` tool is there too, and with
    # `with_skills`, the `load_skill` tool.
    def tools : Hash(String, Tool)
      offered = @tools.reject { |_, tool| hidden_from_model?(tool) }
      built_in = [] of Tool
      @code_execution_tool.try { |tool| built_in << tool }
      @skill_loader.try { |loader| built_in << loader if skills.any? }
      built_in.concat(@file_tools)
      tool_search_tool.try { |tool| built_in << tool }
      wait_tool.try { |tool| built_in << tool }
      (built_in + mcp.reachable_tools).each do |tool|
        next if hidden_from_model?(tool)

        name = tool.qualified_name
        if offered.has_key?(name)
          raise ArgumentError.new("Two tools are named #{name}. Rename one with `tool :#{name}, as:`")
        end

        offered[name] = tool
      end
      offered
    end

    # Returns the tools whose definitions stay out of the model's context
    # until the provider's tool search loads them, as a Hash like `tools`.
    # Providers without tool search receive them as ordinary tools.
    #
    #     chat.with_tools(Weather).with_tools(Catalog.new, defer: true)
    #     chat.deferred_tools.keys # => ["catalog"]
    def deferred_tools : Hash(String, Tool)
      names = deferred_tool_names
      tools.select { |name, _| names.includes?(name) }
    end

    # Connects MCP servers, each an MCP instance or class, and gives the model
    # their tools. The servers are contacted when the chat first needs their
    # tools. Pass nil to disconnect them all. Returns `self`.
    #
    # The chat closes the servers it built from a class when it disconnects
    # them, or when another server takes their name. Instances you pass in
    # stay open: close them with `MCP#close`.
    #
    #     chat.with_mcp(Linear.new(user: current_user), Files)
    #     chat.mcp.linear
    #
    # Pass `defer: true` to keep every tool of these servers out of the
    # model's context until the provider's tool search loads it, or
    # `defer: false` to offer them up front despite `MCP.defer`. See
    # `deferred_tools`.
    #
    #     chat.with_mcp(GitHub, defer: true)
    def with_mcp(*servers, defer : Bool? = nil) : self
      if servers.size == 1 && servers[0].nil?
        @mcp.disconnect(self)
        @mcp = MCP::Collection.new
        @mcp_deferrals.clear
      else
        servers.each { |server| connect_mcp(server, defer) }
      end
      self
    end

    private def connect_mcp(server : Nil, defer : Bool?) : Nil
    end

    private def connect_mcp(servers : Array, defer : Bool?) : Nil
      servers.each { |server| connect_mcp(server, defer) }
    end

    private def connect_mcp(servers : Tuple, defer : Bool?) : Nil
      servers.each { |server| connect_mcp(server, defer) }
    end

    private def connect_mcp(server : MCP | MCP.class | MCP::Definition, defer : Bool?) : Nil
      connected = @mcp.connect(server, self)
      @mcp_deferrals[connected.name] = defer
    end

    # Enables tools that run on the provider's servers, such as web search
    # or code execution. Accepts portable alias names, alias-with-options
    # keywords whose options use the provider's own vocabulary, and raw
    # Hashes passed to the provider verbatim, so provider tools CrystalLLM
    # has no alias for yet work without an update. Entries add to any tools
    # enabled earlier. Enabling an alias again replaces its options, and an
    # identical raw Hash is not repeated, so a chat sends each tool once.
    # Pass nil to clear them all. Returns `self`.
    #
    #     chat.with_provider_tools(:web_search)
    #     chat.with_provider_tools(:web_search, :code_execution)
    #     chat.with_provider_tools(web_search: {allowed_domains: ["crystal-lang.org"]})
    #     chat.with_provider_tools({type: "web_search_20260318", name: "web_search"})
    #
    # The tool steps the model ran come back on `Message#server_tool_calls`,
    # citations from search tools on `Message#citations`, and per-use billing
    # counters on `message.tokens.server_tool_use`.
    #
    # Raises UnsupportedServerToolError at request time when the provider
    # has no provider-tool support or does not define a requested alias.
    def with_provider_tools(*tools, **tools_with_options) : self
      count = 0
      only_nil = false
      tools.each do |tool|
        count += 1
        only_nil = tool.nil?
      end
      if count == 1 && only_nil && tools_with_options.empty?
        @provider_tools = [] of Tools::ProviderTools::Entry
        return self
      end

      additions = Tools::ProviderTools.normalize(tools, tools_with_options)
      @provider_tools = Tools::ProviderTools.merge(@provider_tools, additions)
      self
    end

    # Configures how the model uses the registered tools. *choice* constrains
    # tool use to `:auto`, `:none`, `:required`, a tool name, or a Tool
    # class or instance. *calls* limits how many tool calls one response may
    # contain: `:one` (or 1) and `:many` ask the provider, and a larger
    # Integer runs at most that many of a response's calls to the chat's
    # tools, in the response's order. Each call past it gets an error result
    # straight away, without running or asking for approval, and emits one
    # `tool_calls_capped.crystal_llm` event per response. It is off by
    # default. *concurrency* runs tool calls concurrently: true or `:fibers`.
    # *workers* limits how many of a response's calls run at once under
    # *concurrency*. The others wait their turn, and every call still runs.
    # Without it they all start together. *rounds* limits how many model
    # responses that ask for tools one `complete` may run, however many
    # calls each holds. It is off by default. Once the last round's results
    # are saved, `complete` raises ToolRoundLimitError instead of asking the
    # model again, and another `complete` continues with a fresh count, as
    # does a pause for a person. `step` is not limited. *cost* limits what
    # one `complete` may spend, in US dollars, as `cost` counts it: every
    # provider attempt of the turn, fallbacks and compaction summaries
    # included. It is off by default. Once the turn has spent that much,
    # `complete` raises CostLimitError before asking the model again, as
    # *rounds* does, and so it does once the turn's cost is unknown, because
    # a model has no price. A failed attempt whose cost is unknown, such as
    # a request that timed out, is left out of the sum, so a retry or a
    # fallback goes on. The request that crosses the limit still finishes,
    # so a turn can spend more than it. *timeout* limits how many seconds
    # each local tool call may run, for tools that declare no `Tool.timeout`
    # of their own. A call past it is stopped and answered with an error
    # result, as `Tool.timeout` describes. It is off by default. An omitted
    # option is left unchanged; passing nil explicitly resets that option
    # (`concurrency: nil` returns to the configured default, and `nil` for
    # *rounds*, *workers*, *cost*, or *timeout* removes the limit). Returns
    # `self`.
    #
    #     chat.with_tools(Weather, Search).with_tool_options(choice: :required)
    #     chat.with_tool_options(calls: :one, concurrency: :fibers)
    #     chat.with_tool_options(concurrency: true, workers: 4)
    #     chat.with_tool_options(rounds: 25, calls: 50)
    #     chat.with_tool_options(cost: 0.50)
    #     chat.with_tool_options(timeout: 30)
    #     chat.with_tool_options(choice: nil)
    #
    # A tool choice is a String, as ruby_llm's is a Symbol: a tool named
    # "auto", "none", or "required" cannot be told from the mode of that
    # name, there as here.
    def with_tool_options(*, choice : String | Symbol | Tool | Tool.class | Nil | Omitted = Omitted.new,
                          calls : String | Symbol | Int | Nil | Omitted = Omitted.new,
                          concurrency : Bool | String | Symbol | Nil | Omitted = Omitted.new,
                          workers : Int | Nil | Omitted = Omitted.new,
                          rounds : Int | Nil | Omitted = Omitted.new,
                          cost : Number | Nil | Omitted = Omitted.new,
                          timeout : Number | Nil | Omitted = Omitted.new) : self
      apply_tool_choice(choice) unless choice.is_a?(Omitted)
      apply_tool_calls(calls) unless calls.is_a?(Omitted)
      apply_tool_concurrency(concurrency) unless concurrency.is_a?(Omitted)
      @tool_workers = normalize_limit("workers", workers) unless workers.is_a?(Omitted)
      @tool_rounds = normalize_limit("rounds", rounds) unless rounds.is_a?(Omitted)
      @tool_cost = normalize_cost_limit(cost) unless cost.is_a?(Omitted)
      @tool_timeout = normalize_tool_timeout(timeout) unless timeout.is_a?(Omitted)
      self
    end

    # Switches the chat to *model_id* and its provider. Pass *provider* to
    # disambiguate, and `assume_model_exists: true` to skip registry
    # validation for custom or private models. Pass nil to return to the
    # configured default model. Returns `self`.
    #
    # *protocol* overrides the wire protocol the provider would pick for the
    # model, such as `:responses` or `:chat_completions` for OpenAI. It stays
    # nil by default, meaning the provider chooses the protocol for each
    # request. A bare `with_model` resets the override to nil, just as it
    # re-resolves the provider from the model.
    #
    # Raises ModelNotFoundError if *model_id* is not in the registry and
    # *assume_model_exists* is false.
    #
    #     chat.with_model("claude-sonnet-5")
    #     chat.with_model("gpt-6.1-sol", protocol: :chat_completions)
    def with_model(model_id : String?, *, provider : String | Symbol | Nil = nil,
                   protocol : String | Symbol | Nil = nil, assume_model_exists : Bool = false) : self
      @model, @provider = Chat.resolve_model(@config, model_id, provider, assume_model_exists)
      @protocol = protocol.try(&.to_s)
      self
    end

    # Sets fallback models to try, in order, when generation fails. *on*
    # selects the error classes that trigger a fallback; the default,
    # `Fallback::DEFAULT_ERRORS`, covers transient provider and network
    # errors. Keep it unless you have a reason: providers signal overload as
    # HTTP 529 (OverloadedError) or 503 (ServiceUnavailableError), so a list
    # narrowed by name misses some, and an *on* that adds an error should
    # add it to the default list. Cancelling the chat never triggers a
    # fallback, and neither does another process taking over a persisted
    # chat or an error your streaming block or a message or fallback
    # callback raises. Nor does any error raised once the reply is in the
    # transcript, such as one from an instrumentation subscriber. Pass nil
    # to remove all fallbacks and restore the default error classes. Returns
    # `self`.
    #
    # While a fallback is left, a timeout, a failed connection, or a retry
    # wait longer than two seconds moves on to it at once instead of
    # retrying the same model. A fallback that took over answers the rest
    # of that `complete`, including its tool rounds; the next one starts on
    # the chat's own model. A fallback CrystalLLM can't use is skipped: an
    # unknown model, a provider without its configuration, or a model
    # CrystalLLM can't turn `with_thinking` on or off for.
    #
    #     chat.with_fallbacks("gpt-4.1-mini", "claude-haiku-4-5")
    #     chat.with_fallbacks(nil)
    #
    # With `drop_unsupported: true`, when a model rejects a parameter with
    # UnsupportedParameterError, the chat retries that model without it: the
    # temperature, thinking, the output cap, citations, or a key of
    # `with_provider_options`. A model that rejects another parameter is
    # retried without that one too, and each is dropped at most once. The
    # next model starts again from the request as written. The chat keeps
    # its settings for later requests. `before_fallback` and
    # `after_fallback` receive each retry as a Fallback from the model to
    # itself, whose `Fallback#dropped_parameter` names the parameter.
    # Without the option, nothing is ever dropped.
    #
    #     chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true)
    def with_fallbacks(*models, on : Exception.class | Array(Exception.class) = Fallback::DEFAULT_ERRORS,
                       drop_unsupported : Bool = false) : self
      fallbacks = [] of Fallback
      models.each { |model| collect_fallbacks(model, fallbacks) }
      @fallbacks = fallbacks
      @fallback_errors = if fallbacks.empty?
                           Fallback::DEFAULT_ERRORS
                         elsif on.is_a?(Array)
                           on.map(&.as(Exception.class))
                         else
                           [on] of Exception.class
                         end
      @drop_unsupported = drop_unsupported
      self
    end

    # Sets the sampling temperature for subsequent requests. Pass nil to
    # return to the model's default sampling behavior. Returns `self`.
    #
    #     chat.with_temperature(0.2)
    def with_temperature(temperature : Number?) : self
      @temperature = temperature.try(&.to_f64)
      self
    end

    # Caps the number of tokens the model may generate. Pass nil to remove
    # the limit. Returns `self`.
    #
    #     chat.with_max_output_tokens(1000)
    def with_max_output_tokens(max_output_tokens : Int?) : self
      @max_output_tokens = max_output_tokens.try(&.to_i64)
      self
    end

    # Configures extended thinking for models that support it. With no
    # arguments, CrystalLLM uses the current model's registered default.
    # Pass false to disable thinking, or tune it with *effort* (`:low`,
    # `:medium`, `:high`, `:none`, or a provider-specific tier such as
    # `:minimal`, `:xhigh`, or `:max`, passed through as-is), *budget* (a
    # token count), and *display* (`:summarized` or `:omitted`, controlling
    # whether providers that support it return readable thinking text).
    # Accepts keywords or an options Hash. Passing nil raises ArgumentError.
    # Returns `self`.
    #
    #     chat.with_thinking
    #     chat.with_thinking(false)
    #     chat.with_thinking(effort: :high)
    #     chat.with_thinking(budget: 10_000)
    #     chat.with_thinking(display: :summarized)
    def with_thinking(enabled : Bool | Nil = true, **options) : self
      thinking_from(enabled, Support::JSONValue.object(**options))
    end

    # :ditto:
    def with_thinking(options : Hash | NamedTuple, **more) : self
      given = {} of String => JSON::Any
      options.each { |name, value| given[name.to_s] = Support::JSONValue.any(value) }
      thinking_from(true, given.merge(Support::JSONValue.object(**more)))
    end

    # Returns the thinking options resolved for the current model, or nil
    # when thinking was not configured or needs no provider control. When
    # the model registry has no thinking controls for the model, returns
    # the request itself, `{"enabled" => true}` or `{"enabled" => false}`;
    # the request then raises ArgumentError.
    def thinking : Hash(String, JSON::Any)?
      config = @thinking.try(&.resolve(@model, strict: false))
      return unless config

      Support::JSONValue.compact(Support::JSONValue.object(effort: config.effort, budget: config.budget,
        display: config.display, enabled: config.enabled))
    end

    # Enables document citations, so the model backs its claims with quotes
    # from attached files. Pass false to disable. Passing nil raises
    # ArgumentError. Returns `self`.
    #
    #     chat.with_citations
    #     response = chat.ask "Who created Crystal?", with: "facts.txt"
    #     response.citations.each { |citation| puts citation.cited_text }
    def with_citations(enabled : Bool? = true) : self
      raise ArgumentError.new("with_citations accepts true or false") if enabled.nil?

      @citations = enabled
      self
    end

    # Enables provider prompt caching. With no arguments the provider's
    # default behavior applies; options apply where supported. `ttl:` is a
    # lifetime as a provider String, seconds, or a `Time::Span`. Pass a
    # CachedContent from `CrystalLLM.cache` to attach an explicit content
    # cache, or `id:` with its name. Pass false to stop CrystalLLM from
    # sending cache controls or rendering explicit cache boundaries. A
    # provider may still cache prompts implicitly. Passing nil raises
    # ArgumentError. Returns `self`.
    #
    #     chat.with_caching
    #     chat.with_caching(ttl: "1h")
    #     chat.with_caching(ttl: 1.hour)
    #     chat.with_caching(cache)
    #     chat.with_caching(false)
    #
    # What the chat keeps, and hands to the provider, is the options as a
    # `Hash(String, JSON::Any)` (empty for the provider's default), or
    # false: a `Time::Span` is its seconds, and a CachedContent its name.
    def with_caching(enabled : Bool? = true) : self
      if enabled.nil?
        raise ArgumentError.new("with_caching accepts true, false, a CachedContent, or caching options")
      end

      @caching = enabled ? {} of String => JSON::Any : false
      self
    end

    # :ditto:
    def with_caching(cache : CachedContent) : self
      @caching = {"id" => JSON::Any.new(cache.name)}
      self
    end

    # :ditto:
    def with_caching(options : Hash | NamedTuple) : self
      caching = {} of String => JSON::Any
      options.each { |name, value| caching[name.to_s] = caching_value(value) }
      @caching = caching
      self
    end

    # :ditto:
    def with_caching(**options) : self
      with_caching(options)
    end

    # Enables context compaction, so a long conversation keeps going
    # instead of overflowing the context window: the earlier turns are
    # condensed into a summary that stands in for them in every later
    # request. `messages` keeps every message. The options mean the same on
    # every provider:
    #
    # - *at*: the input-token count that triggers compaction. Without it,
    #   the provider's own default, or where CrystalLLM writes the summary,
    #   the lowest of 60% of the model's context window, the prompt size
    #   where its price for long prompts starts, and 400,000 tokens. Pass it
    #   for a model the registry has no window for, or the chat never
    #   compacts (CrystalLLM logs a warning once).
    # - *instructions*: a custom prompt for the summary.
    # - *pause_after*: end the turn once compaction runs, instead of
    #   continuing straight into the answer.
    # - *model*: the model that writes the summary, a model id or a Model
    #   from the registry, billed at its own price. Without it, the chat's
    #   model.
    #
    # Where the provider compacts on its own with every option given
    # (Anthropic, and OpenAI or Azure with no more than *at*), the request
    # asks it to. Elsewhere CrystalLLM writes the summary itself: once a
    # turn's last response measured *at* input tokens or more, it keeps the
    # latest whole turns that fit 15% of *at*, always at least the latest
    # one, summarizes the turns before them, and adds the summary to
    # `messages` as an assistant message, whose `Message#compaction?` is
    # true. The summary covers enough that the next request lands near half
    # of *at*, and the next compaction waits until the conversation has
    # grown by a quarter of *at* since. Between the tool rounds of a long
    # turn it first leaves out results the model already answered from, with
    # no summary, and summarizes the turns before the running one only when
    # that is not enough. Unless *model* names another model than the
    # chat's, the summary is asked for at the end of the request the chat
    # would send next, so it reads the provider's prompt cache; a reply that
    # calls a tool, has no text, or fails is written again from a
    # transcript, as it always is for another *model* and after a refusal as
    # too long. Its request is streamed, its output capped at 8,192 tokens
    # or a quarter of a smaller summary model's window, and it goes through
    # the usage ledger like any other. A transcript is cut to fit the
    # summary model's window. A summary that doesn't finish, or that would
    # cover turns none of which fit that window, is never stored. A
    # compaction that fails is logged and instrumented, never raised: the
    # turn has its answer, and the next one tries again. A turn compacts
    # before its answer when the previous measured response reached *at* and
    # there are turns older than the ones kept; cancelling that summary
    # stops the turn, as a cancel during the answer does. A request the
    # provider refuses as too long (ContextLengthExceededError) is sent once
    # more after everything before the latest turn is summarized, and the
    # first refusal raises when that can't help.
    #
    # Pass false to disable; passing nil raises ArgumentError. Raises
    # ModelNotFoundError for a *model* the registry doesn't have. Returns
    # `self`.
    #
    #     chat.with_compaction
    #     chat.with_compaction(at: 50_000)
    #     chat.with_compaction(at: 100_000, instructions: "Keep every decision.")
    #     chat.with_compaction(at: 100_000, model: "gemini-3.5-flash-lite")
    #     chat.with_compaction(false)
    #
    # A Model given as *model* is kept in `compaction` as the Hash of its
    # "id" and "provider".
    def with_compaction(enabled : Bool? = true) : self
      raise ArgumentError.new("with_compaction accepts true, false, or compaction options") if enabled.nil?

      @compaction = enabled ? {} of String => JSON::Any : false
      self
    end

    # :ditto:
    def with_compaction(options : Hash | NamedTuple) : self
      @compaction = normalize_compaction(options)
      self
    end

    # :ditto:
    def with_compaction(**options) : self
      with_compaction(options)
    end

    # Keeps tool results within shares of the model's context window, from
    # the model registry, in place of `Configuration#context_budget`. Pass
    # nil to remove the budget. Returns `self`.
    #
    # - *per_result*: a tool result longer than this share is cut when it is
    #   added, ending with a note that tells the model to ask for less.
    # - *per_request*: when a request would take more than this share, the
    #   oldest tool results are left out of what is sent, each replaced by a
    #   one-line note. The transcript keeps them. The results of the latest
    #   round go out whenever they fit. The cut point moves in steps, so the
    #   request prefix, and the provider's prompt cache, hold for many
    #   rounds.
    # - *window*: the context window in tokens, for a model the registry has
    #   no window for. It wins over the registry's.
    #
    #     chat.with_context_budget(per_result: 0.25, per_request: 0.7)
    #     chat.with_context_budget(window: 128_000, per_request: 0.7)
    #
    # Shares are above 0 and at most 1. Sizes are estimated from characters,
    # at two a token. Without a known window the budget does nothing, and
    # the chat logs a warning once.
    def with_context_budget(budget : Hash | NamedTuple | Nil = NamedTuple.new, **shares) : self
      @context_budget = ContextBudget.normalize(budget, **shares)
      @context_budget_chosen = true
      @context_budget_warned = false
      self
    end

    # Lets the model run code in a Sandbox. The model gets one tool,
    # `run_code`, that runs Ruby, Python, JavaScript, or a shell script in a
    # fresh run directory, with read-only copies of the conversation's
    # files, and returns the output and every file the code writes there as
    # attachments on the tool result. With `with_file_store`, runs work with
    # the chat's files instead: with `FileStore::Directory`, in the store's
    # folder, where attachments are at their own paths. With other stores,
    # runs still have read-only copies of the conversation's files in
    # `attachments/`, copy in the other files the model names, and what the
    # code writes is saved back. The options are:
    #
    # *sandbox*: the sandbox every call runs in, or a Proc returning it.
    # Default: `Configuration#sandbox`.
    #
    # *escalate_to*: sandboxes the model may ask for, one call at a time,
    # as an Array named after their classes (WorkspaceSandbox is
    # `workspace`) or a Hash of names to sandboxes. Each call that asks
    # waits for `approve`.
    #
    # *languages*: the languages the model may use, from `:ruby`,
    # `:python`, `:javascript`, and `:shell`. Default: Ruby and shell, plus
    # Python and JavaScript when their packages are declared.
    #
    # *gems*, *python*, *npm*: gems, Python packages, and npm packages
    # (without their install scripts) installed once and available to every
    # run of their language.
    #
    # *gem_home*, *virtualenv*, *node_modules*: a GEM_HOME, a Python
    # virtualenv, or a `node_modules` directory with packages already
    # installed, used instead of *gems*, *python*, or *npm*.
    #
    # *mounts*: directories mounted read-only in each run directory, keyed
    # by their path there, or a Proc called before each run that returns
    # them.
    #
    # *tools*: the tools code may call. `true` gives it every tool from
    # `with_tools` or `with_mcp` except those that require approval or run
    # in the background, or an Array of Tool classes, instances, and names,
    # which may name those too. The model calls these tools only from code,
    # often called code mode. The code runs in the sandbox, in Ruby, Python,
    # or JavaScript, and the tools in the application, so it works with any
    # model that calls tools.
    #
    # *native*: `true` to run the code that calls *tools* on the provider's
    # servers instead, with Anthropic and OpenAI.
    #
    # Accepts keywords or an options Hash. Pass `false` to disable it.
    # Passing nil raises ArgumentError. Returns `self`.
    #
    #     chat.with_code_execution
    #     chat.with_code_execution(gems: %w[prawn], python: %w[pandas matplotlib])
    #     chat.with_code_execution(sandbox: ReadOnlySandbox, escalate_to: [WorkspaceSandbox, OnlineSandbox])
    #     chat.with_code_execution(mounts: {"templates" => "app/templates/reports"})
    #     chat.with_code_execution(tools: [Inventory, Demand])
    #     chat.with_code_execution(tools: true, native: true)
    #     chat.with_code_execution(false)
    #
    # Raises ConfigurationError when no sandbox is configured. Code the
    # model runs with `run_code` never runs outside a sandbox. To run code on
    # the provider's servers instead, use `with_provider_tools(:code_execution)`.
    #
    # Divergence from ruby_llm: `code_execution` returns the options as a
    # `CodeExecution::Options`, which `with_code_execution` also takes.
    def with_code_execution(enabled = true, **options) : self
      apply_code_execution(CodeExecution.options(enabled, **options))
    end

    private def apply_code_execution(options : CodeExecution::Options | Bool) : self
      @code_execution_tool = options.is_a?(CodeExecution::Options) ? build_code_execution_tool(options) : nil
      @code_execution = options
      self
    end

    private def build_code_execution_tool(options : CodeExecution::Options) : CodeExecution
      written = ->(file : StoredFile) { run_callbacks { @callbacks.after_file_write.each(&.call(file)) }; nil }
      CodeExecution.new(
        sandbox: options.sandbox,
        attachments: -> { messages.flat_map(&.attachments) },
        file_store: -> { file_store },
        attached_files: -> { @file_references.try(&.attached_files(messages)) || [] of StoredFile },
        written: written,
        skills: -> { mounted_skills },
        chat: self,
        config: -> { @config },
        package_cache_dir: @config.package_cache_dir,
        approval: ->(tool_call : ToolCall) { escalation_approved?(tool_call) },
        gated: -> { served_skill_loaded? },
        code_tools: -> { program_tools },
        escalate_to: options.escalate_to || CodeExecution::Escalations.new,
        mounts: options.mounts || CodeExecution::Mounts.new,
        languages: options.languages,
        gems: options.gems || [] of String,
        python: options.python || [] of String,
        npm: options.npm || [] of String,
        gem_home: options.gem_home,
        virtualenv: options.virtualenv,
        node_modules: options.node_modules)
    end

    # Gives the model skills: folders of instructions, scripts, and files
    # in the open Agent Skills format. Called bare or with `true`, adds
    # every skill directly under `Skill.roots`, `app/skills` by default.
    # Symbols name folders under the roots, and Strings and `Path`s are
    # paths to skill folders. Pass `false` to remove every skill. Passing
    # nil raises ArgumentError. Returns `self`.
    #
    #     chat.with_skills
    #     chat.with_skills(:invoices, :reports)
    #     chat.with_skills(:invoices, "vendor/skills/pdf")
    #     chat.with_skills(false)
    #
    # Every request lists each skill's name and description, and the model
    # loads a skill's instructions and files with its `load_skill` tool.
    #
    # Raises SkillNotFoundError for a missing skill, InvalidSkillError for
    # a `SKILL.md` that breaks the specification, and ArgumentError when
    # two skills share a name.
    #
    # With `with_code_execution`, each skill folder is mounted read-only in
    # every run at `skills/<name>/`, so the model can run the skill's
    # scripts.
    def with_skills(*skills) : self
      selection = Skill.selection(skills)
      @skills = selection == false ? [] of Skill : Skill.merge(@skills, Skill.resolve(selection))
      self
    end

    # Gives the chat files the model works with through tools, so a file
    # reaches the model only when it asks for it:
    #
    # * Every attachment is kept in the store. The model sees the files
    #   attached to the latest question, and those it opens with
    #   `read_file`, in full until the next question; after that, and for
    #   files other tools return, it sees one line naming the file.
    # * A tool result longer than *inline_limit* characters is saved under
    #   `results/`, and the model gets its start and the file's path.
    # * `write_file` and `edit_file` change only a file the model read, as
    #   it is now, so the model never writes over a change it hasn't seen.
    # * With `with_code_execution`, code runs in the store's folder when it
    #   has one, such as `FileStore::Directory`, changing the files in
    #   place. With other stores, each run has read-only copies of the
    #   attachments in `attachments/`, copies in the files the model names
    #   to change or read, and what the code writes is saved back to the
    #   store.
    #
    # *store* is a folder path, for a `FileStore::Directory`, `:memory`, for
    # a new `FileStore::Memory`, or a FileStore. Without it, the chat gets a
    # new `FileStore::Memory`.
    #
    # *inline_limit* is the characters a tool result may have and still go
    # to the model whole, or false to send every result whole; tools can set
    # their own with `Tool.inline_limit`. Default: 10,000.
    #
    # *tools* names the tools the model gets: `:read` for `list_files`,
    # `read_file`, and `search_files`, and `:write`, `:edit`, and `:delete`
    # for `write_file`, `edit_file`, and `delete_file`. Default:
    # `%i[read write edit]`. Raises ArgumentError without `:read`, since
    # older attachments and long results reach the model through it.
    #
    # Pass nil to remove the store and its tools. Returns `self`.
    #
    #     chat.with_file_store
    #     chat.with_file_store("tmp/chats/42")
    #     chat.with_file_store(:memory)
    #     chat.with_file_store(CrystalLLM::FileStore::Directory.new("tmp/chats/42"))
    #     chat.with_file_store(inline_limit: 20_000)
    #     chat.with_file_store(tools: :read)
    #     chat.with_file_store(tools: %i[read write edit delete])
    #     chat.with_file_store(nil)
    #
    # Text files are read as text; register converters, such as the OCR
    # converter for PDFs and images, in `Configuration#file_converters` to
    # read more.
    def with_file_store(store : FileReferences::StoreArgument? = :memory, *,
                        inline_limit : Int | Bool = FileReferences::INLINE_LIMIT,
                        tools = FileStore::Tools::DEFAULT) : self
      FileReferences.validate(store, inline_limit: inline_limit, tools: tools) unless store.nil?
      resolved = store.nil? ? nil : FileReferences.resolve(store)
      @file_references.try(&.forget(@attachment_replacements))
      written = ->(file : StoredFile) { run_callbacks { @callbacks.after_file_write.each(&.call(file)) }; nil }
      @file_references = resolved && FileReferences.new(store: resolved, inline_limit: inline_limit, tools: tools,
        config: -> { @config }, written: written)
      @file_tools = build_file_tools(written)
      self
    end

    # Returns the FileStore attached with `with_file_store`, or nil without
    # one.
    #
    #     chat.file_store.try(&.list)
    #     chat.file_store.try(&.read("notes/plan.md"))
    def file_store : FileStore?
      @file_references.try(&.store)
    end

    # Identifies the end user behind the conversation for the provider's
    # abuse monitoring. Providers without an equivalent field omit it. Pass
    # nil to remove it. Returns `self`.
    #
    #     chat.with_end_user("user-123").ask "Hello"
    #
    # The value is sent as given, so use an opaque id such as a hash of your
    # user id, never personal data.
    def with_end_user(end_user : String?) : self
      @end_user = end_user
      self
    end

    # Attributes the usage of every attempt the chat makes to *owner*, such
    # as a user or an account record: each request, the tools it runs, the
    # file converters it triggers, and compaction. The `usage.crystal_llm`
    # event carries it, and a usage
    # ledger stores it with each row. It wins over `CrystalLLM.with_owner`,
    # and over the owner a persisted chat's record names. Pass nil to remove
    # it. Returns `self`.
    #
    #     chat.with_owner(current_user).ask "Summarize this thread"
    #
    # CrystalLLM never sends the owner to the provider; see `with_end_user`
    # for the identifier providers receive.
    def with_owner(owner : Accounting::Usage::Owner?) : self
      @owner = owner
      self
    end

    # Rebinds the chat to *context*, a Context built with
    # `CrystalLLM.context`, so subsequent requests use its configuration.
    # Pass nil to return to the global `CrystalLLM.config`. Returns `self`.
    def with_context(context : Context?) : self
      @context = context
      @config = context.try(&.config) || CrystalLLM.config
      @file_references.try(&.forget(@attachment_replacements))
      with_model(@model.id, provider: @provider.slug, protocol: @protocol, assume_model_exists: true)
      apply_tool_concurrency(nil) unless @concurrency_chosen
      @context_budget = @config.context_budget unless @context_budget_chosen
      self
    end

    # Sets options in the provider's request vocabulary, merged into the
    # request payload as-is and overriding CrystalLLM's defaults. Replaces
    # any previously set provider options; nil clears them. Returns `self`.
    #
    #     chat.with_provider_options(service_tier: "flex")
    def with_provider_options(provider_options : Hash | NamedTuple | Nil) : self
      options = {} of String => JSON::Any
      provider_options.try(&.each { |name, value| options[name.to_s] = Support::JSONValue.any(value) })
      @provider_options = options
      self
    end

    # :ditto:
    def with_provider_options(**provider_options) : self
      raise ArgumentError.new("with_provider_options needs options, or nil to clear them") if provider_options.empty?

      with_provider_options(provider_options)
    end

    # Sets extra HTTP headers sent with completion requests, replacing any
    # previously set headers; nil clears them. Returns `self`. The
    # provider's own headers, such as authentication and API version
    # headers, win over a header of the same name set here, and a header set
    # here wins over the same one in `Configuration#request_headers`.
    #
    #     chat.with_headers({"anthropic-beta" => "fine-grained-tool-streaming-2025-05-14"})
    def with_headers(headers : Hash | NamedTuple | Nil) : self
      given = {} of String => String
      headers.try(&.each { |name, value| given[name.to_s] = value.to_s })
      @headers = given
      self
    end

    # Sets the schema for structured output. Accepts a JSON Schema Hash, a
    # `Schema` class or instance, or any object responding to
    # `to_json_schema`. Returns `self`.
    #
    #     class PersonSchema < CrystalLLM::Schema
    #       string :name
    #       integer :age
    #     end
    #
    #     chat.with_schema(PersonSchema)
    #     response = chat.ask("Generate a person named Alice who is 30 years old")
    #     response.parsed # => {"name" => "Alice", "age" => 30}
    #
    # Pass *validate* a Proc, or an object with a `call`, to check each
    # answer beyond what the schema can express. It receives the parsed
    # answer, a `JSON::Any`, and returns its errors: a String, an Array of
    # Strings, an object with `full_messages`, or nil or an empty Array when
    # the answer is valid. An answer that fails stays in the conversation, a
    # user message lists its errors, and the model answers again, up to
    # *retries* times, 1 by default. An answer that is not valid JSON fails
    # too. When the retries are spent, `complete` raises
    # OutputValidationError.
    #
    #     chat.with_schema(PersonSchema, retries: 2, validate: ->(person : JSON::Any) {
    #       "Age must be at least 18" if person["age"].as_i < 18
    #     })
    #
    # Pass *validate* a class to check each answer with its validations. It
    # needs a `new` that takes the parsed answer, a `Hash(String,
    # JSON::Any)`, and instances that respond to `valid?` and `errors`. An
    # invalid instance sends its errors back to the model the same way. An
    # answer that is not a JSON object fails without building one, and an
    # error `new` raises is raised as it is.
    #
    #     chat.with_schema(BookingSchema, validate: Booking)
    #
    # Pass nil to remove the schema, returning the chat to plain text
    # responses. A schema set without *validate* removes the validator.
    def with_schema(schema : Nil, *, validate = nil, retries : Int = 1) : self
      check_output_retries(retries)
      @schema = nil
      apply_output_validation(nil, retries)
      self
    end

    # :ditto:
    def with_schema(schema : Hash | NamedTuple, *, validate = nil, retries : Int = 1) : self
      check_output_retries(retries)
      validator = OutputValidation.validator(validate)
      @schema = normalize_schema_payload(Support::JSONValue.any(schema).as_h)
      apply_output_validation(validator, retries)
      self
    end

    # :ditto:
    def with_schema(schema : Schema.class, *, validate = nil, retries : Int = 1) : self
      with_schema(schema.new.to_json_schema, validate: validate, retries: retries)
    end

    # :ditto:
    def with_schema(schema, *, validate = nil, retries : Int = 1) : self
      with_schema(schema.to_json_schema, validate: validate, retries: retries)
    end

    # Sets a JSON Schema written as keywords. Without any, it removes the
    # schema.
    #
    #     chat.with_schema(type: "object", properties: {name: {type: "string"}})
    def with_schema(*, validate = nil, retries : Int = 1, **json_schema) : self
      return with_schema(nil, validate: validate, retries: retries) if json_schema.empty?

      with_schema(json_schema, validate: validate, retries: retries)
    end

    # Registers a callback that runs before each assistant response or tool
    # result is appended to the conversation. Callbacks are additive: every
    # registered block runs. Returns `self`.
    def before_message(&block : ->) : self
      @callbacks.before_message << block
      self
    end

    # Registers a callback that receives each assistant response, each tool
    # result message, and each user message a queued message becomes, once
    # it has been appended. Returns `self`.
    #
    #     chat.after_message { |message| puts message.content }
    def after_message(&block : Message ->) : self
      @callbacks.after_message << block
      self
    end

    # Registers a callback that wraps the moment each queued message joins
    # the conversation. It receives the QueuedMessage and *join*, and runs
    # in the loop's fiber. `join.call` adds the user Message and returns it.
    # Returns `self`.
    #
    #     chat.around_join do |queued, join|
    #       message = join.call
    #       audit_log << {queued.sender, message.try(&.content)}
    #     end
    #
    # A block that never calls *join* withdraws the message: it leaves the
    # queue without joining, and the turn goes on. A block that raises
    # leaves the message queued and out of the conversation. Several blocks
    # nest in the order they were registered, the first outermost, and
    # `after_message` runs once they all return. When an inner block
    # withdraws the message, `join.call` in an outer block returns nil.
    #
    # On a persisted chat, `join.call` takes attributes for the new record.
    # A plain chat has no such columns, so its *join* raises ArgumentError
    # when given attributes. Registering the same Proc again does nothing.
    def around_join(&block : QueuedMessage, Join ->) : self
      @callbacks.around_join << block unless @callbacks.around_join.includes?(block)
      self
    end

    # Registers a callback that receives each local ToolCall before the tool
    # executes. Returns `self`.
    #
    #     chat.before_tool_call { |tool_call| puts tool_call.name }
    def before_tool_call(&block : ToolCall ->) : self
      @callbacks.before_tool_call << block
      self
    end

    # Registers a callback that wraps each local tool's execution. It
    # receives the ToolCall and *run*, a Proc that runs the tool and returns
    # its result. Returns `self`.
    #
    #     chat.around_tool_call { |tool_call, run| Tenant.with(account) { run.call } }
    #
    # The block runs in the fiber that runs the tool, so fiber-local state
    # it sets reaches the tool, also with concurrent tool execution. It runs
    # after `before_tool_call` and before `after_tool_result`. Several
    # blocks nest in the order they were registered, the first outermost.
    # When the block calls *run*, the result is the tool's, whatever the
    # block returns. One that rescues an error the tool raised gives the
    # model its message.
    #
    # A block that never calls *run* skips the tool, and what it returns
    # becomes the call's result, as if the tool had returned it:
    #
    #     chat.around_tool_call do |tool_call, run|
    #       next {error: "Orders are read-only."} if tool_call.name == "cancel_order"
    #
    #       run.call
    #     end
    #
    # When it returns nil, the model is told the call did not run. An outer
    # block's *run* returns the result an inner block gave. Once the tool
    # has run, its result stays, also when *run* is called again and a block
    # answers that time.
    #
    # Only a tool pauses a call. A Task the block returns is sent to the
    # model as text, because the tool's `Tool#resume` would have to carry on
    # a task it never started. Call *run* and let the tool return it.
    def around_tool_call(&block : ToolCall, Proc(ToolOutcome) -> _) : self
      @callbacks.around_tool_call << Callbacks::AroundToolCall.new do |tool_call, run|
        value = block.call(tool_call, run)
        Proc(ToolOutcome?).new { Chat.answered_outcome(value) }
      end
      self
    end

    # What an `around_tool_call` block's value answers a skipped call with.
    #
    # :nodoc:
    def self.answered_outcome(value) : ToolOutcome?
      return if value.nil? || value.is_a?(Paused)

      result = Tool.result(value)
      result.is_a?(Task) ? result.to_s.as(ToolOutcome) : result.as(ToolOutcome)
    end

    # Registers a callback that receives each local tool's result after
    # execution. Returns `self`.
    def after_tool_result(&block : Tool::Content ->) : self
      @callbacks.after_tool_result << block
      self
    end

    # Registers a callback that receives the ToolCall and a Progress each
    # time a running local tool reports what it is doing, with
    # `Tool#progress`. Returns `self`.
    #
    #     chat.after_tool_progress do |tool_call, progress|
    #       puts "#{tool_call.name}: #{progress.message}"
    #     end
    #
    # The callback runs in the fiber that reports, before the tool's result.
    # With concurrent tool execution, callbacks for different tool calls can
    # interleave.
    def after_tool_progress(&block : ToolCall, Progress ->) : self
      @callbacks.after_tool_progress << block
      self
    end

    # Registers a callback that receives each StoredFile the conversation
    # writes to the chat's FileStore (see `with_file_store`): attachments as
    # they are kept, long tool results, the files tools write, and the files
    # code run with `with_code_execution` writes or changes.
    def after_file_write(&block : StoredFile ->) : self
      @callbacks.after_file_write << block
      self
    end

    # Registers a callback that receives the Fallback attempt after the
    # current model fails and before the next model is tried, or the same
    # model again without a parameter it rejected. Returns `self`.
    def before_fallback(&block : Fallback ->) : self
      @callbacks.before_fallback << block
      self
    end

    # Registers a callback that receives the Fallback attempt once it has
    # succeeded or failed. Returns `self`.
    def after_fallback(&block : Fallback ->) : self
      @callbacks.after_fallback << block
      self
    end

    # Registers a callback that receives the fully rendered request payload
    # before it is sent and may mutate it in place. Runs after all
    # CrystalLLM formatting and `with_provider_options` merging. Returns
    # `self`.
    #
    #     chat.before_request { |payload| Log.debug { payload.to_json } }
    def before_request(&block : Protocol::Payload ->) : self
      @callbacks.before_request << block
      self
    end

    # Converts attachments the current protocol cannot render with the
    # given block. Returns `self`. The block receives an Attachment and
    # returns a replacement Attachment, or nil to keep the existing error.
    # Blocks run in registration order until one returns a replacement.
    # The transcript keeps the original file, even when the model changes.
    # The chat converts each attachment once and reuses the replacement,
    # and its upload, on later requests.
    #
    #     chat.convert_unsupported_attachments do |attachment|
    #       text = TextExtraction.call(attachment)
    #       CrystalLLM::Attachment.new(IO::Memory.new(text), filename: "extracted.txt") if text
    #     end
    def convert_unsupported_attachments(&block : Attachment -> Attachment?) : self
      @callbacks.unsupported_attachment << block
      self
    end

    # Deprecated: iterate `messages` instead. Yields each Message in the
    # conversation. The Enumerable methods built on it, such as `map` and
    # `count`, are deprecated with it. Warns through `CrystalLLM.deprecator`.
    # CrystalLLM 3.0 removes them.
    #
    #     chat.messages.each { |message| puts message.content }
    def each(& : Message ->) : Nil
      CrystalLLM.deprecator.deprecate("Enumerable on #{self.class}", replacement: "#{self.class}#messages",
        removal: "3.0")
      messages.each { |message| yield message }
    end

    # Returns token usage aggregated across every provider attempt this chat
    # has made, including retries and attempts that produced no message.
    #
    #     chat.tokens.input
    def tokens : Tokens
      Tokens.aggregate(usage_entries.map(&.tokens))
    end

    # Returns a Cost aggregating every provider attempt this chat has made,
    # including retries and attempts that produced no message.
    #
    #     chat.cost.total
    def cost : Cost
      Cost.aggregate(usage_entries.map(&.cost), complete: usage_entries.all?(&.cost_available?))
    end

    # Counts input tokens for the conversation, including instructions,
    # function tools, structured output, thinking, and attachments. Pass
    # *message* to include it as a staged user message without mutating the
    # chat. Returns an Integer.
    #
    #     chat.with_instructions("Be terse.").with_tools(Weather)
    #     chat.count_tokens("What's the weather in Berlin?")
    #
    # Provider tools, provider options, compaction, and `before_request`
    # hooks are not included. Raises Error when the provider has no token
    # counting endpoint.
    @[Raises]
    def count_tokens(message : String? = nil) : Int64
      owned do
        rescued do
          request_messages = messages.dup
          unless message.nil?
            request_messages << coerce_message(Message.new(role: :user, content: message, config: @config))
          end
          @provider.count_tokens(
            preprocessed_messages(request_messages),
            model: @model,
            tools: request_tools,
            tool_prefs: request_tool_prefs,
            thinking: resolved_thinking,
            schema: @schema,
            citations: @citations,
            caching: request_caching,
            protocol: @protocol
          )
        end
      end
    end

    # Compacts the conversation's model context now and returns the
    # assistant Message that holds it, or nil when there is nothing older
    # than the latest turn to summarize. Where CrystalLLM writes the
    # summary, it covers every turn before the latest one, however few.
    # Every earlier message remains in `messages`.
    #
    #     chat.ask "Remember these project requirements..."
    #     chat.compact
    #     chat.ask "Which requirement should we implement first?"
    #
    # - *instructions*: a custom prompt for the summary.
    # - *model*: the model that writes the summary, a model id or a Model
    #   from the registry, billed at its own price.
    #
    # Each defaults to what `with_compaction` gave, and neither turns on
    # automatic compaction, so an application can compact from a job of its
    # own after an answer:
    #
    #     chat.compact(model: "gemini-3.5-flash-lite")
    #
    # A provider with a compaction endpoint (OpenAI, Azure, xAI, and
    # Ollama's Responses API) compacts on its own, unless there are
    # *instructions* or a *model*; the message then has empty text and
    # carries the provider's compacted context internally. Elsewhere
    # CrystalLLM writes the summary as `with_compaction` describes, whatever
    # the conversation measures. When the summary model's window can't hold
    # every turn before the latest one, the oldest are left out of its
    # request and the summary still stands in for them: they stay in
    # `messages` but are no longer sent.
    #
    # Uses the current instructions, request hooks, and headers, which go
    # only to the chat's own provider. Records reported usage and runs the
    # normal message callbacks. Raises PendingToolCallsError until pending
    # tool calls have been answered, and ModelNotFoundError for a *model*
    # the registry doesn't have.
    @[Raises]
    def compact(*, instructions : String? = nil, model : String | Model | Nil = nil) : Message?
      owned do
        rescued do
          raise_if_cancelled!
          raise_if_pending_tool_calls!
          options = compaction_options
          options = options.merge({"instructions" => JSON::Any.new(instructions)}) if instructions
          options = options.merge({"model" => Chat.compaction_value(model)}) if model
          if manual_compaction?(options)
            compact_on_provider
          else
            summarize_context(summarizer(options), latest_only: true)
          end
        rescue error : CancelledError
          @cancelled = false
          raise error
        end
      end
    end

    private def compact_on_provider : Message
      usage_start = usage_entries.size
      payload = instrumentation_payload(streaming: false)
      CrystalLLM.instrument("compaction.crystal_llm", payload, config: @config) do |event|
        result = provider_compaction
        record_out_of_band_usage(result) if usage_entries.size == usage_start
        recording_compaction { record_generated_message(result, usage_start, keep_unfinished: true) }
        record_completion_event(event, result)
        result
      end
    end

    # Replaces the conversation with *new_messages*, coercing each element
    # into a Message. Accepts Message objects, attribute Hashes, and records
    # responding to `to_llm`.
    def messages=(new_messages : Nil)
      @messages = [] of Message
    end

    # :ditto:
    def messages=(new_messages : Array)
      @messages = new_messages.map { |message| coerce_message(message).as(Message) }
    end

    # :ditto:
    def messages=(new_message : Message | Hash(String, JSON::Any))
      @messages = [coerce_message(new_message)] of Message
    end

    # Replaces the usage ledger. Used by a persistence integration when
    # rebuilding a persisted chat.
    #
    # :nodoc:
    def usage_entries=(entries : Array(Accounting::Usage::Entry)?)
      @usage_entries = entries || [] of Accounting::Usage::Entry
    end

    # Hooks installed by a persistence integration.
    #
    # :nodoc:
    def run=(@run : Run)
    end

    # :nodoc:
    def message_queue=(@message_queue : Queue?)
    end

    # :nodoc:
    def tool_call_state=(@tool_call_state : ToolCallState)
    end

    # Runs the block with *callbacks*, a Proc for each callback name,
    # registered, and takes those Procs out again when the block ends. A
    # copy of the chat made meanwhile starts without them.
    #
    #     chat.scoped_callbacks(after_message: ->(message : Message) { log(message) }) { chat.complete }
    #
    # :nodoc:
    def scoped_callbacks(**callbacks : **T, &) forall T
      outer = @scoped_callbacks
      added = [] of {String, Void*, Void*}
      {% for name in T.keys %}
        @callbacks.{{ name.id }} << callbacks[{{ name.symbolize }}]
        added << { {{ name.stringify }}, callbacks[{{ name.symbolize }}].pointer, callbacks[{{ name.symbolize }}].closure_data }
      {% end %}
      @scoped_callbacks = outer + added
      begin
        yield
      ensure
        @scoped_callbacks = outer
        @callbacks.remove(added)
      end
    end

    # The chat's queue, built on first use.
    protected def message_queue : Queue
      @message_queue ||= build_message_queue
    end

    # Appends a message to the conversation and returns it as a Message.
    # Accepts a Message, an attribute Hash, attributes as keywords, or a
    # record responding to `to_llm`.
    #
    #     chat.add_message(role: :user, content: "What's the capital of France?")
    def add_message(message_or_attributes) : Message
      message = prepare_message(message_or_attributes)
      @messages << message
      message
    end

    # :ditto:
    def add_message(**attributes) : Message
      add_message(Message.new(**attributes, config: @config))
    end

    # :nodoc:
    def prepare_message(message_or_attributes) : Message
      prepare_message(message_or_attributes) { |_id| false }
    end

    # Returns the Message to append for *message_or_attributes*, its tool
    # calls under ids no call in the conversation has. The block answers
    # whether an id is taken elsewhere, as by a record.
    #
    # :nodoc:
    def prepare_message(message_or_attributes, & : String -> Bool) : Message
      message = coerce_message(message_or_attributes)
      return ToolCallIds.answer(message, messages) if message.tool_result?
      return message unless message.tool_call?

      reused = message.tool_calls.any? do |call|
        id = call.id
        id.nil? || !find_tool_call(id).nil? || yield(id)
      end
      reused ? ToolCallIds.new.assign(message) : message
    end

    # Deprecated: mark the message itself with `Message#cache_until_here`,
    # or pass `cache_until_here:` to `with_instructions`. Marks the latest
    # message as an explicit prompt cache boundary. Warns through
    # `CrystalLLM.deprecator`. CrystalLLM 3.0 removes it. Returns `self`.
    #
    #     chat.with_instructions(policy, cache_until_here: {ttl: "1h"})
    #     chat.add_message(role: :user, content: handbook).cache_until_here
    #
    # Raises ArgumentError if the chat has no messages.
    def cache_until_here(*, ttl : String | Int | Time::Span | Nil = nil) : self
      CrystalLLM.deprecator.deprecate("#{self.class}#cache_until_here",
        replacement: "Message#cache_until_here or with_instructions(cache_until_here:)", removal: "3.0")
      message = messages.last?
      raise ArgumentError.new("No messages to cache") unless message

      message.cache_until_here(ttl: ttl)
      self
    end

    # Receives a completion produced out-of-band (e.g. by a batch), running
    # the same callbacks as a synchronous completion so persistence works
    # unchanged. The block runs once the response is in the conversation,
    # before the callbacks that follow it.
    #
    # :nodoc:
    def add_completion(response : Message, *, record_usage : Bool = false) : Message
      add_completion(response, record_usage: record_usage) { }
    end

    # :ditto:
    def add_completion(response : Message, *, record_usage : Bool = false, & : ->) : Message
      owned do
        if response.crystal_llm_usage_entries.empty?
          record_out_of_band_usage(response)
        elsif record_usage
          response.crystal_llm_usage_entries.each { |entry| record_usage_entry(entry) }
        end
        run_before_message
        added = add_message(response)
        yield
        run_after_message(added)
        added
      end
    end

    # :nodoc:
    def add_usage_entry(entry : Accounting::Usage::Entry) : Accounting::Usage::Entry
      record_usage_entry(entry)
    end

    # Returns the request payload this chat would send to the provider for
    # its next completion, with `before_request` hooks applied. Useful for
    # inspecting and testing request output.
    def render : Hash(String, JSON::Any)
      owned do
        check_requested_tool_choice
        @provider.render(
          with_mcp_outages(preprocessed_messages),
          tools: request_tools,
          provider_tools: @provider_tools,
          tool_prefs: request_tool_prefs,
          temperature: @temperature,
          max_output_tokens: @max_output_tokens,
          model: @model,
          provider_options: Support::Utils.deep_dup(@provider_options),
          schema: @schema,
          thinking: resolved_thinking,
          citations: @citations,
          caching: request_caching,
          compaction: server_compaction,
          end_user: @end_user,
          protocol: @protocol,
          before_request: @callbacks.before_request
        )
      end
    end

    # Refuses to stage a user message onto an unfinished tool round, which
    # providers reject. Called by `ask_later` here and by a persistence
    # integration before it persists anything.
    #
    # :nodoc:
    def raise_if_pending_tool_calls! : Nil
      response = pending_tool_response
      return unless response

      names = pending_tool_calls(response).map(&.name).uniq
      raise PendingToolCallsError.new(
        "The last response has unanswered tool calls (#{names.join(", ")}). " \
        "Run complete, answering their questions (see pending_questions) and waiting for " \
        "their tasks, before asking again.")
    end

    # Closes the calls of the latest round that a raising tool left without
    # a result, as unfinished, the way `cancel` does, so the next request is
    # valid and no finished call runs again. Unlike a cancel, the turn goes
    # on: the next `complete` asks the model, without forcing another tool
    # call. A call that waits on a person, or that another process runs,
    # stays pending. A call that raised once its questions were answered is
    # closed too, so the answers don't run it again.
    #
    # :nodoc:
    def close_unfinished_tool_calls : Nil
      response = pending_tool_response
      return unless response

      clear_tool_choice if forced_tool_choice?
      pending_tool_calls(response).each do |tool_call|
        next if running_elsewhere?(tool_call) || paused?(tool_call) || approval_pending?(tool_call)

        record_tool_call_input(tool_call, nil)
        run_before_message
        run_after_message(add_message(unfinished_result(tool_call)))
      end
    end

    # :nodoc:
    def self.resolve_model(config : Configuration, model_id : String?, provider : String | Symbol | Nil,
                           assume_model_exists : Bool) : {Model, Provider}
      model_id ||= config.default_model
      model, resolved = Models.resolve(model_id, provider: provider, assume_model_exists: assume_model_exists,
        config: config)
      {model || raise(ModelNotFoundError.new("Unknown model: #{model_id}")), resolved}
    end

    private def ask_and_complete(message : String | MCP::Prompt | Nil, attachments,
                                 on_chunk : Protocol::ChunkHandler?) : Message
      owned do
        rescued do
          ask_later(message, with: attachments)
          complete_turn(on_chunk) || raise Error.new("The chat has no messages")
        end
      end
    end

    private def complete_turn(on_chunk : Protocol::ChunkHandler?) : Message?
      owned do
        rescued do
          agent_run do
            deliver_background_results
            resuming = !answered?
            run_tools if resumable_tasks?
            @background_polled = true
            continue_turn(steering_only: resuming, on_chunk: on_chunk)
          rescue error : CancelledError
            @cancelled = false
            raise error
          ensure
            @background_polled = false
          end
        end
      end
    end

    private def take_step(on_chunk : Protocol::ChunkHandler?) : Message?
      owned do
        rescued do
          agent_run do
            advance(steering_only: false, on_chunk: on_chunk)
          end
        end
      end
    end

    private def generate_response(on_chunk : Protocol::ChunkHandler?) : Message
      owned do
        rescued do
          agent_run do
            raise_if_cancelled!

            compacting_when_too_long { generate_on_model(on_chunk) }
          rescue error : CancelledError
            @cancelled = false
            raise error
          end
        end
      end
    end

    private def register_tool(tool : Nil, defer : Bool?) : Nil
    end

    private def register_tool(tool : Tool, defer : Bool?) : Nil
      raise ArgumentError.new("#{tool.class} has no name. Define `def self.tool_name`") if tool.name.empty?

      name = tool.qualified_name
      existing = @tools[name]?
      if existing && {existing.namespace, existing.name} != {tool.namespace, tool.name}
        raise ArgumentError.new("Two tools are named #{name}. Rename one with `tool :#{name}, as:`")
      end

      @tools[name] = tool
      @tool_deferrals[name] = defer.nil? ? tool.deferred? : defer
    end

    private def register_tool(tools : Array | Tuple, defer : Bool?) : Nil
      tools.each { |tool| register_tool(tool, defer) }
    end

    # Registers each of *tools* by its own type: `Tuple#each` would yield the
    # union of the given classes, which Crystal widens to every Tool class.
    private def register_each_tool(tools : T, defer : Bool?) : Nil forall T
      {% for i in 0...T.size %}
        register_tool(tools[{{ i }}], defer)
      {% end %}
    end

    # A class: an Agent class answers `to_tool`, and a Tool class is
    # instantiated.
    private def register_tool(tool_class : T.class, defer : Bool?) : Nil forall T
      if tool_class.responds_to?(:to_tool)
        register_tool(tool_class.to_tool, defer)
      else
        register_tool(tool_class.new, defer)
      end
    end

    private def register_tool(tool, defer : Bool?) : Nil
      if tool.responds_to?(:to_tool)
        register_tool(tool.to_tool, defer)
      else
        raise ArgumentError.new("Expected a CrystalLLM::Tool class or instance, got #{tool.class}")
      end
    end

    private def collect_fallbacks(model : Nil, fallbacks : Array(Fallback)) : Nil
    end

    private def collect_fallbacks(models : Array | Tuple, fallbacks : Array(Fallback)) : Nil
      models.each { |model| collect_fallbacks(model, fallbacks) }
    end

    private def collect_fallbacks(model, fallbacks : Array(Fallback)) : Nil
      fallbacks << Fallback.build(model)
    end

    private def thinking_from(enabled : Bool?, options : Hash(String, JSON::Any)) : self
      raise ArgumentError.new("with_thinking accepts false or thinking options") if enabled.nil?
      raise ArgumentError.new("with_thinking(false) does not accept options") if !enabled && !options.empty?
      if options.values.any?(&.raw.nil?)
        raise ArgumentError.new("thinking options cannot be nil; pass false to disable")
      end

      unsupported = options.keys - THINKING_OPTIONS
      unless unsupported.empty?
        raise ArgumentError.new("with_thinking accepts #{format_option_keys(THINKING_OPTIONS)}, " \
                                "got #{format_option_keys(unsupported)}")
      end

      @thinking = if !enabled
                    Thinking::Config.disabled
                  elsif options.empty?
                    Thinking::Config.default
                  else
                    budget = options["budget"]?.try(&.raw)
                    Thinking::Config.new(
                      effort: Support::JSONValue.string?(options["effort"]?),
                      budget: budget.is_a?(Int64) || budget.is_a?(Float64) ? budget : nil,
                      display: Support::JSONValue.string?(options["display"]?))
                  end
      self
    end

    private def caching_value(value) : JSON::Any
      case value
      when CachedContent then JSON::Any.new(value.name)
      when Time::Span    then JSON::Any.new(value.total_seconds.to_i64)
      else                    Support::JSONValue.any(value)
      end
    end

    private def resolved_thinking : Thinking::Config?
      @thinking.try(&.resolve(@model))
    end

    private def request_caching : Protocol::Caching
      configured = @caching
      return configured unless configured.is_a?(Hash)

      caching = configured
      caching = @provider.fallback_caching(caching, model: @model, protocol: @protocol) if @answering_fallback
      key = @run.cache_key
      if key.nil? || configured.has_key?("key") || !@provider.cache_key?(model: @model, protocol: @protocol)
        return caching
      end

      caching.merge({"key" => JSON::Any.new(key)})
    end

    private def normalize_compaction(options : Hash | NamedTuple) : Hash(String, JSON::Any)
      compaction = Chat.compaction_options(options)
      unsupported = compaction.keys - COMPACTION_OPTIONS
      if unsupported.empty?
        compaction["model"]?.try { |model| summary_model(model) }
        return compaction
      end

      raise ArgumentError.new(
        "with_compaction accepts #{format_option_keys(COMPACTION_OPTIONS)}, " \
        "got #{format_option_keys(unsupported)}. Provider-specific settings " \
        "go through with_provider_options.")
    end

    # Returns *options* for `with_compaction` as the JSON values a chat
    # keeps. A Model is the Hash of its id and provider.
    #
    # :nodoc:
    def self.compaction_options(options : Hash | NamedTuple) : Hash(String, JSON::Any)
      compaction = {} of String => JSON::Any
      options.each { |name, value| compaction[name.to_s] = compaction_value(value) }
      compaction
    end

    # :nodoc:
    def self.compaction_value(value) : JSON::Any
      return Support::JSONValue.any({id: value.id, provider: value.provider}) if value.is_a?(Model)

      Support::JSONValue.any(value)
    end

    private def format_option_keys(keys : Array(String)) : String
      keys.join(", ") { |key| ":#{key}" }
    end

    private def coerce_message(message : Message) : Message
      message.conversation = self
      message
    end

    private def coerce_message(attributes : Hash(String, JSON::Any)) : Message
      coerce_message(Message.new(attributes))
    end

    private def coerce_message(attributes : NamedTuple) : Message
      coerce_message(Message.new(**attributes, config: @config))
    end

    private def coerce_message(message : Nil) : Message
      raise ArgumentError.new("Message cannot be nil")
    end

    # Crystal picks this overload for a union, as in an Array that mixes
    # Messages, Hashes, and records, so each member is sent to its own.
    private def coerce_message(record) : Message
      case record
      when Message                 then coerce_message(record)
      when Hash(String, JSON::Any) then coerce_message(record)
      when NamedTuple              then coerce_message(record)
      when Nil                     then coerce_message(record)
      else                              coerce_message(record.to_llm)
      end
    end

    private def normalize_schema_payload(raw_schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      schema_def = extract_schema_definition(raw_schema)
      strict = extract_schema_strict(raw_schema, schema_def)
      build_schema_payload(raw_schema, schema_def, strict)
    end

    private def extract_schema_definition(schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      definition = schema["schema"]?.try(&.as_h?) || schema
      Support::Utils.strip_schema_metadata(Support::Utils.deep_dup(definition))
    end

    private def extract_schema_strict(schema : Hash(String, JSON::Any),
                                      schema_def : Hash(String, JSON::Any)) : JSON::Any?
      return schema["strict"] if schema.has_key?("strict")

      schema_def.delete("strict")
    end

    private def build_schema_payload(schema : Hash(String, JSON::Any), schema_def : Hash(String, JSON::Any),
                                     strict : JSON::Any?) : Hash(String, JSON::Any)
      # As ruby_llm's `schema[:name] || schema[:title]`: only a missing or
      # null value falls through, an empty String does not.
      name = [schema["name"]?, schema["title"]?].find { |value| !value.nil? && !value.raw.nil? }
      payload = {
        "name"   => JSON::Any.new(sanitize_schema_name(name ? (name.as_s? || name.raw.to_s) : "response")),
        "schema" => JSON::Any.new(schema_def),
      }
      payload["strict"] = strict if strict && !strict.raw.nil?
      description = schema["description"]?
      payload["description"] = description if description && !description.raw.nil?
      payload
    end

    private def sanitize_schema_name(name : String) : String
      sanitized = name.gsub(/[^a-zA-Z0-9_-]/, "_")
      sanitized.empty? ? "response" : sanitized
    end

    private def run_before_message : Nil
      run_callbacks { @callbacks.before_message.each(&.call) }
    end

    private def run_after_message(message : Message) : Nil
      run_callbacks { @callbacks.after_message.each(&.call(message)) }
    end

    private def run_fallback_callbacks(callbacks : Array(Proc(Fallback, Nil)), fallback : Fallback) : Nil
      run_callbacks { callbacks.each(&.call(fallback)) }
    end

    # A callback's error never moves the chat on to a fallback model, so the
    # chat remembers which one it was.
    private def run_callbacks(& : ->) : Nil
      without_fallback_ready { yield }
    rescue error : Exception
      @callback_error = error
      raise error
    end

    private def raise_if_cancelled! : Nil
      observe_cancellation
      Support::Cancellation.check
    end

    private def observe_cancellation : Nil
      @cancelled = true if @run.cancellation_requested?
      raise CancelledError.new if @cancelled
    end

    # The transport retries through the checkpoint, so a cancelled request
    # stops at its failure. A chat cancelled while a request failed was going
    # to stop anyway, so the cancellation is what the caller hears about.
    private def cancellable_request(& : -> T) : T forall T
      checkpoint = Proc(Nil).new { observe_cancellation }
      begin
        Support::Cancellation.nest(checkpoint) { yield }
      rescue error : Error
        raise_if_cancelled!
        raise error
      end
    end

    private def mounted_skills : Hash(String, String)
      skills.compact_map { |skill| skill.path.try { |path| {Skill::Loader.mount_path(skill), path} } }.to_h
    end

    private def build_file_tools(written : Proc(StoredFile, Nil)) : Array(Tool)
      references = @file_references
      return [] of Tool unless references

      store = references.store
      FileStore::Tools.classes(references.tools).map do |tool|
        tool.new(store: -> { store }, config: -> { @config }, written: written).as(Tool)
      end
    end

    private def build_message_queue(queued : Array(QueuedMessage) = [] of QueuedMessage) : Queue
      MessageQueue.new(queued) do |message|
        run_around_join(message) do |attributes|
          raise ArgumentError.new("join takes attributes only on a persisted chat") unless attributes.empty?

          add_message(role: :user, content: message.content, attachments: message.attachments)
        end
      end
    end

    # Runs the turn, then compacts after its answer. A message that steers
    # while that summary is written, or while it fails, joins the turn.
    # Returns the summary a turn paused on with *pause_after*, or nil.
    # Stops once the turn waits, as for an approval, once the summary was
    # cancelled, or, with *pause_after*, once a summary was written, even
    # with steering still queued, which the call that resumes it answers.
    private def answer_with_steering(steering_only : Bool, on_chunk : Protocol::ChunkHandler?) : Message?
      paused = run_rounds(steering_only, on_chunk)
      until paused
        summary = cost_spent? ? nil : compact_when_due
        break if summary == false || waiting? || message_queue.none?(steering_only: true)

        paused = paused_on(summary) || run_rounds(true, on_chunk)
      end
      paused
    end

    # The tool rounds count for the whole turn, across the steering that
    # joins it, so the *rounds* cap holds however often the turn resumes.
    private def run_rounds(steering_only : Bool, on_chunk : Protocol::ChunkHandler?) : Message?
      stalled = false
      until settled?(steering_only) || waiting?
        boundary = pending_tool_response.nil?
        paused = boundary ? paused_on(start_round) : nil
        return paused if paused

        move = advance(steering_only: steering_only, on_chunk: on_chunk)
        break if placeholder?(move)

        @turn_rounds += 1 if boundary && pending_tool_response
        stalled = stalled_round?(stalled, generated: boundary, move: move)
        steering_only ||= boundary
      end
      nil
    end

    private def start_round : Message | Bool | Nil
      raise_if_tool_rounds_spent!(@turn_rounds)
      raise_if_cost_spent!
      summary = compact_when_due(between_rounds: true)
      raise_if_cost_spent! unless paused_on(summary)
      summary
    end

    # The summary the turn pauses on: *summary*, with `pause_after:`.
    private def paused_on(summary : Message | Bool | Nil) : Message?
      summary if summary.is_a?(Message) && Support::JSONValue.truthy?(compaction_options["pause_after"]?)
    end

    private def poll_before_advance : Nil
      deliver_background_results unless @background_polled || pending_tool_response
      @background_polled = false
    end

    private def advance(*, steering_only : Bool, on_chunk : Protocol::ChunkHandler?) : Message?
      poll_before_advance
      return nil if settled?(steering_only)

      begin
        raise_if_cancelled!
        take_queued_messages(steering_only: steering_only) unless pending_tool_response
        return nil if answered?
        return generate_response(on_chunk) unless pending_tool_response

        before = messages.size
        run_tools
        messages.size > before ? messages.last : nil
      rescue error : CancelledError
        stop_tool_round
        raise error
      end
    end

    # A round can stall once while another process lets its claim go, and
    # goes on the next time, perhaps to pause. A second stall in a row that
    # leaves nothing to wait on would repeat forever.
    private def stalled_round?(stalled : Bool, *, generated : Bool, move : Message?) : Bool
      return false if generated || move
      return true unless stalled && !waiting?

      ids = pending_tool_response.try { |response| pending_tool_calls(response).map(&.id) } || [] of String?
      raise StalledToolRound.new(
        "CrystalLLM made no progress on tool calls #{ids.join(", ")}: they neither ran nor wait")
    end

    private def turn_result : Message?
      pending_tool_response || trailing_tool_results.find(&.halted?) || last_non_system_message || messages.last?
    end

    private def raise_if_tool_rounds_spent!(rounds : Int32) : Nil
      limit = @tool_rounds
      return unless limit && rounds >= limit

      raise ToolRoundLimitError.new(
        "Reached the tool round limit (#{limit}). Every tool call has its result, so call complete " \
        "to continue, or raise the limit with with_tool_options(rounds:).")
    end

    # *cause* is the failed attempt that would have gone to a fallback.
    private def raise_if_cost_spent!(cause : Exception? = nil) : Nil
      return unless cost_spent?

      limit = @tool_cost
      spent = turn_cost
      if spent.nil?
        raise CostLimitError.new(
          "Can't keep the turn within the cost limit ($#{limit}): a request's cost is unknown. Give its model " \
          "a price with config.price, or remove the limit with with_tool_options(cost: nil).", cause: cause)
      end

      raise CostLimitError.new(
        "Reached the cost limit ($#{limit}) after spending $#{spent.to_f64.round(6)}. Every tool call has " \
        "its result, so call complete to continue, or raise the limit with with_tool_options(cost:).", cause: cause)
    end

    # Only a run is limited: `step`, `generate`, and `compact` ask the model
    # outside one, whatever the last `complete` spent.
    private def cost_spent? : Bool
      limit = @tool_cost
      return false unless limit && @stand_ins

      spent = turn_cost
      spent.nil? || spent >= exact_amount(limit)
    end

    # Sums decimal amounts exactly: as Floats, 0.01 and 0.06 add up to less
    # than 0.07, and a turn that spent its limit would ask once more. nil
    # when an entry's cost is unknown.
    private def turn_cost : BigDecimal?
      spent = BigDecimal.new(0)
      usage_entries.skip(@turn_usage_start).each do |entry|
        total = entry.cost_available? ? entry.cost.total : nil
        next if total.nil? && entry.failed?
        return unless total

        spent += exact_amount(total)
      end
      spent
    end

    private def exact_amount(amount : Number) : BigDecimal
      BigDecimal.new(amount.to_s)
    end

    private def stop_waiting : Nil
      raise_if_cancelled! if waiting?
    rescue error : CancelledError
      stop_tool_round
      raise error
    end

    private def stop_tool_round : Nil
      @cancelled = false
      cancel_tasks
      close_unstarted_tool_calls
    end

    private def settled?(steering_only : Bool) : Bool
      answered? && message_queue.none?(steering_only: steering_only)
    end

    private def last_conversation_message : Message?
      latest_conversation_messages.first?
    end

    # The conversation's messages, latest first, without the instructions,
    # the summaries, and what a stopped run left blank.
    private def latest_conversation_messages : Iterator(Message)
      messages.reverse_each.reject do |message|
        message.role == "system" || placeholder?(message) || Compaction.summary?(message)
      end
    end

    private def answered? : Bool
      return false if pending_tool_response

      last = last_conversation_message
      return true unless last

      case last.role
      when "user" then false
      when "tool" then ended_by_tools?
      else             !last.tool_call? && !unfinished?(last)
      end
    end

    # A tool that halted ends the turn once its round has every result.
    private def ended_by_tools? : Bool
      trailing_tool_results.any? { |result| result.halted? || result.cancelled? } ||
        latest_conversation_messages.skip_while(&.tool_result?).first?.try(&.cancelled?) == true
    end

    private def trailing_tool_results : Array(Message)
      latest_conversation_messages.take_while(&.tool_result?).to_a
    end

    private def generate_once(*, stream_tracker : Protocol::ChunkHandler? = nil, usage_start : Int32? = nil,
                              on_chunk : Protocol::ChunkHandler?) : Message
      usage_start ||= usage_entries.size
      resumed = unfinished?(messages.last?)
      streamed = String::Builder.new
      tracker = Protocol::ChunkHandler.new do |chunk|
        chunk.content.try { |content| streamed << content }
        stream_tracker.try(&.call(chunk))
        nil
      end
      begin
        generate_attempt(stream_tracker: tracker, usage_start: usage_start, on_chunk: on_chunk)
      rescue error : CancelledError
        keep_cancelled_reply(streamed.to_s, usage_start) unless resumed
        raise error
      end
    end

    private def generate_attempt(*, stream_tracker : Protocol::ChunkHandler?, usage_start : Int32,
                                 on_chunk : Protocol::ChunkHandler?) : Message
      raise_if_cancelled!

      entries_before = usage_entries.size
      payload = instrumentation_payload(streaming: !on_chunk.nil?)
      announced = !on_chunk.nil?
      last = messages.last?
      resumed = unfinished?(last) ? last : nil
      timing = Timing.new
      progress = Protocol::ProgressRecorder.new do |partial|
        timing.pause do
          run_before_message unless announced
          announced = true
          record_progress(partial)
        end
        nil
      end
      call_entries = [] of Accounting::Usage::Entry
      usage_recorder = Protocol::UsageRecorder.new do |entry|
        call_entries << entry
        record_usage_entry(entry)
        nil
      end
      timed_tracker = Protocol::ChunkHandler.new do |chunk|
        timing.chunk(chunk)
        stream_tracker.try(&.call(chunk))
        nil
      end

      CrystalLLM.instrument("chat.crystal_llm", payload, config: @config) do |event|
        result = provider_completion(usage_recorder: usage_recorder, progress_recorder: progress,
          stream_tracker: timed_tracker, on_request: -> { timing.start }, on_chunk: on_chunk)
        timing.finish
        event["response_tokens"] = result.tokens
        call_entries << record_out_of_band_usage(result) if call_entries.empty?
        record_generated_message(result, usage_start, announce: !announced, resumed: resumed)
        record_completion_event(event, result)
        result
      ensure
        unless event["response_tokens"]?
          event["response_tokens"] = Tokens.aggregate(usage_entries[entries_before..].map(&.tokens))
        end
        timing.record(event, Tokens.aggregate(call_entries.map(&.tokens)))
      end
    end

    # Keeps the text a cancelled stream showed, as a reply marked
    # cancelled. Tool calls it had not finished and its thinking, whose
    # signature would not verify, are left out.
    private def keep_cancelled_reply(text : String, usage_start : Int32) : Nil
      return if text.strip.empty?

      reply = Message.new(role: :assistant, content: text, model: @model.id, finish_reason: :cancelled)
      link_completion_usage(reply, usage_start)
      note_fallback(reply)
      add_message(reply)
      run_after_message(reply)
    end

    private def record_generated_message(result : Message, usage_start : Int32, *, announce : Bool = true,
                                         resumed : Message? = nil, keep_unfinished : Bool = false) : Nil
      raise_if_cancelled!
      link_completion_usage(result, usage_start, resumed)
      note_fallback(result)
      run_before_message if announce
      keep_unfinished ? add_message(result) : replace_unfinished(result)
      @generated_response = result
      run_after_message(result)
    end

    # An unfinished response stands in the transcript while it continues,
    # so a later `complete` resumes it when the run stops early.
    private def record_progress(partial : Message) : Nil
      replace_unfinished(partial)
      raise_if_cancelled!
      @run.record_progress(partial)
    end

    private def note_fallback(message : Message) : Nil
      message.stood_in(model: @model.id, provider: @provider.slug) if @answering_fallback
    end

    private def replace_unfinished(message : Message) : Message
      @messages.pop if unfinished?(messages.last?)
      add_message(message)
    end

    private def unfinished?(message : Message?) : Bool
      !message.nil? && message.role == "assistant" && !message.continuation.nil?
    end

    private def instrumentation_payload(*, streaming : Bool) : Support::Instrumentation::Payload
      empty_tokens = Tokens.new
      payload = Support::Instrumentation::Payload.new
      payload["chat"] = self
      payload["provider"] = @provider.slug
      payload["provider_class"] = @provider.name
      payload["model"] = @model.id
      payload["model_info"] = @model
      payload["input_messages"] = messages.dup
      payload["message_count"] = messages.size
      payload["tools"] = tools.keys
      payload["provider_tools"] = provider_tools
      payload["tool_choice"] = tool_choice
      payload["tool_call_limit"] = tool_prefs["calls"]?.try(&.as_s?)
      payload["temperature"] = @temperature
      payload["max_output_tokens"] = @max_output_tokens
      payload["provider_options"] = provider_options
      payload["schema"] = schema
      payload["thinking"] = resolved_thinking
      payload["citations"] = @citations
      payload["caching"] = @caching
      payload["streaming"] = streaming
      payload["tokens"] = empty_tokens
      payload["cost"] = Cost.new(tokens: empty_tokens, model: @model)
      agent_fields(payload)
    end

    private def record_completion_event(event : Support::Instrumentation::Payload, result : Message) : Nil
      event["response"] = result
      event["messages_after"] = messages.dup
      event["response_role"] = result.role
      event["tokens"] = result.tokens
      event["cost"] = result.cost
      event["response_model"] = result.model
      event["tool_call"] = result.tool_call?
      event["tool_calls"] = result.tool_calls
    end

    private def generate_with_fallbacks(on_chunk : Protocol::ChunkHandler?) : Message
      fallback_queue = fallbacks.dup
      resume_stand_in(fallback_queue)
      attempt = 0
      active_fallback = nil.as(Fallback?)
      streaming = !on_chunk.nil?
      usage_start = usage_entries.size
      block_failed = false
      guarded = on_chunk.try do |block|
        Protocol::ChunkHandler.new do |chunk|
          begin
            without_fallback_ready { block.call(chunk) }
          rescue error : Exception
            block_failed = true
            raise error
          end
          nil
        end
      end

      drops = [] of Proc(Nil)
      begin
        loop do
          chunks_yielded = false
          @generated_response = nil
          tracker = Protocol::ChunkHandler.new do |_chunk|
            chunks_yielded = true
            nil
          end

          result = begin
            with_fallback_ready(fallback_queue) do
              generate_once(stream_tracker: tracker, usage_start: usage_start, on_chunk: guarded)
            end
          rescue error : Exception
            callback_failed = error.same?(@callback_error)
            finish_failed_attempt(active_fallback, error: error, response: @generated_response)
            if block_failed || callback_failed || @generated_response || unfinished?(messages.last?)
              raise error
            end

            active_fallback, attempt = next_attempt!(fallback_queue, drops, error: error, attempt: attempt,
              streaming: streaming, chunks_yielded: chunks_yielded)
            nil
          end
          next unless result

          finish_fallback(active_fallback, response: result)
          return result
        end
      ensure
        @callback_error = nil
        @generated_response = nil
        @answering_fallback = false
        restore_parameters(drops)
      end
    end

    # One `complete` is a run. While it lasts, `@stand_ins` holds the
    # fallback that took over once a model failed with an error in `on:`.
    # Each later request in the run starts on that fallback, and its
    # replies are marked as stood in, rather than waiting on the model that
    # just failed again; the next run starts on the chat's own model.
    private def within_run(&)
      outer = @stand_ins
      @stand_ins = [] of Fallback
      begin
        yield
      ensure
        @stand_ins = outer
      end
    end

    private def resume_stand_in(fallback_queue : Array(Fallback)) : Nil
      stand_in = @stand_ins.try(&.last?)
      return unless stand_in

      index = fallback_queue.index(&.same?(stand_in))
      return unless index

      switch_to_fallback_model(fallback_queue[index])
      fallback_queue.shift(index + 1)
      @answering_fallback = true
    end

    # While a fallback is left, the transport hands a timeout, a failed
    # connection, or a long retry wait to it instead of retrying the same
    # model. Without one, the model is retried as configured.
    private def with_fallback_ready(fallback_queue : Array(Fallback), & : -> T) : T forall T
      return yield if fallback_queue.empty?

      ready = Proc(Error, Bool).new { |error| fallback_error?(error) }
      Transport::Connection.with_fallback_ready(ready) { yield }
    end

    private def without_fallback_ready(&)
      Transport::Connection.with_fallback_ready(nil) { yield }
    end

    # Retries the same model without each parameter it rejects, when the
    # chat opted in, then moves on to the next model with every parameter
    # back. Each parameter is dropped at most once per model.
    private def next_attempt!(fallback_queue : Array(Fallback), drops : Array(Proc(Nil)), *, error : Exception,
                              attempt : Int32, streaming : Bool, chunks_yielded : Bool) : {Fallback, Int32}
      if error.is_a?(UnsupportedParameterError) && (restore = drop_unsupported_parameter(error))
        drops << restore
        return retry_without_parameter!(error: error, attempt: attempt, streaming: streaming,
          chunks_yielded: chunks_yielded)
      end
      restore_parameters(drops)
      raise error unless fallback_error?(error)

      fallback_to_next_model!(fallback_queue, error: error, attempt: attempt, streaming: streaming,
        chunks_yielded: chunks_yielded)
    end

    # Clears the setting *error* names, and the provider option that sets
    # the same request field, for one retry. Returns how to put them back,
    # or nil when the chat did not opt in or set neither.
    #
    # Divergence: ruby_llm names a setting of its own with a Symbol and a
    # provider option with a String. Both are Strings here, so a name among
    # the chat's own settings is that setting when the chat set it, and a
    # provider option otherwise.
    private def drop_unsupported_parameter(error : UnsupportedParameterError) : Proc(Nil)?
      return unless @drop_unsupported

      parameter = error.parameter
      return unless parameter

      setting = drop_setting(parameter)
      field = error.request_field || (setting ? nil : parameter)
      restores = [setting, field.try { |name| drop_provider_option(name) }].compact
      Proc(Nil).new { restores.reverse_each(&.call) } unless restores.empty?
    end

    private def drop_setting(parameter : String) : Proc(Nil)?
      case parameter
      when "temperature"
        original = @temperature
        return unless original

        @temperature = nil
        Proc(Nil).new { @temperature = original }
      when "max_output_tokens"
        limit = @max_output_tokens
        return unless limit

        @max_output_tokens = nil
        Proc(Nil).new { @max_output_tokens = limit }
      when "thinking"
        config = @thinking
        return unless config

        @thinking = nil
        Proc(Nil).new { @thinking = config }
      when "citations"
        return unless @citations

        @citations = false
        Proc(Nil).new { @citations = true }
      end
    end

    private def drop_provider_option(field : String) : Proc(Nil)?
      original = @provider_options
      options = without_path(original, field.split('.'))
      return if options.same?(original)

      @provider_options = options
      Proc(Nil).new { @provider_options = original }
    end

    # Returns *options* without the entry at *path*, dropping a Hash left
    # empty, and the whole entry when the path leads through anything but
    # a Hash. Returns *options* itself when it has no such entry.
    private def without_path(options : Hash(String, JSON::Any), path : Array(String)) : Hash(String, JSON::Any)
      key = path.first
      return options unless options.has_key?(key)

      value = options[key].as_h?
      return options.reject(key) if path.size == 1 || value.nil?

      rest = without_path(value, path.skip(1))
      return options if rest.same?(value)

      rest.empty? ? options.reject(key) : options.merge({key => JSON::Any.new(rest)})
    end

    private def restore_parameters(drops : Array(Proc(Nil))) : Nil
      until drops.empty?
        drops.pop.call
      end
    end

    private def retry_without_parameter!(*, error : UnsupportedParameterError, attempt : Int32, streaming : Bool,
                                         chunks_yielded : Bool) : {Fallback, Int32}
      attempt += 1
      fallback = Fallback.new(model: @model).with_attempt(
        chat: self, error: error, from: @model, to: @model, attempt: attempt, streaming: streaming,
        chunks_yielded: chunks_yielded, dropped_parameter: error.parameter)
      run_fallback_callbacks(@callbacks.before_fallback, fallback)
      {fallback, attempt}
    end

    private def with_model_restored(& : -> T) : T forall T
      original_model = @model
      original_provider = @provider
      original_protocol = @protocol

      begin
        yield
      ensure
        @model = original_model
        @provider = original_provider
        @protocol = original_protocol
      end
    end

    private def switch_to_fallback_model(fallback : Fallback) : self
      from_provider = @provider.slug
      if model = fallback.model
        with_resolved_model(model)
      else
        with_model(fallback.id, provider: fallback.provider, protocol: @protocol)
      end
      @protocol = nil unless @provider.slug == from_provider
      self
    end

    private def with_resolved_model(model : Model) : self
      CrystalLLM.deprecator.deprecated_model(model, config: @config)
      @provider = Provider.resolve!(model.provider).new(@config)
      @model = model
      self
    end

    private def fallback_to_next_model!(fallback_queue : Array(Fallback), *, error : Exception, attempt : Int32,
                                        streaming : Bool, chunks_yielded : Bool) : {Fallback, Int32}
      from_model = @model
      fallback = switch_to_usable_fallback(fallback_queue)
      raise error unless fallback

      raise_if_cost_spent!(error)
      @stand_ins.try do |stand_ins|
        stand_ins.clear
        stand_ins << fallback
      end
      @answering_fallback = true
      attempt += 1
      fallback = fallback.with_attempt(
        chat: self,
        error: error,
        from: from_model,
        to: @model,
        attempt: attempt,
        streaming: streaming,
        chunks_yielded: chunks_yielded
      )
      run_fallback_callbacks(@callbacks.before_fallback, fallback)
      {fallback, attempt}
    end

    private def switch_to_usable_fallback(fallback_queue : Array(Fallback)) : Fallback?
      Fallback.next_usable(fallback_queue) do |fallback|
        model, provider, protocol = @model, @provider, @protocol
        begin
          switch_to_fallback_model(fallback)
          check_fallback_thinking
        rescue error : ConfigurationError
          @model, @provider, @protocol = model, provider, protocol
          raise error
        end
      end.try(&.first)
    end

    private def check_fallback_thinking : Nil
      resolved_thinking
    rescue error : ArgumentError
      raise ConfigurationError.new(error.message)
    end

    private def finish_failed_attempt(fallback : Fallback?, *, error : Exception, response : Message?) : Nil
      if response
        finish_fallback(fallback, response: response)
      else
        finish_fallback(fallback, fallback_error: error)
      end
    end

    private def finish_fallback(fallback : Fallback?, *, response : Message? = nil,
                                fallback_error : Exception? = nil) : Nil
      return unless fallback

      fallback.finish(response: response, fallback_error: fallback_error)
      run_fallback_callbacks(@callbacks.after_fallback, fallback)
    end

    private def fallback_error?(error : Exception) : Bool
      !@run.interrupted_by?(error) && Fallback.error?(error, fallback_errors)
    end

    # Preprocessing builds a per-request view of the conversation: the
    # provider can change through fallbacks or `with_model`, so history keeps
    # the original attachments while each provider's upload is memoized on
    # them. An attachment's store keeps its uploads for later processes.
    #
    # For a request, a system note names the MCP servers that cannot be
    # reached (`with_mcp_outages`).
    #
    # With skills, the listing of the chat's skills is a system message
    # before the first other message, and the files `run_code` returned
    # reach the model as `CodeExecution.for_model` shows them.
    private def preprocessed_messages(list : Array(Message) = messages) : Array(Message)
      list = request_history(Compaction.view(list))
      list = @file_references.try(&.view(list)) || list
      list = context_budget_for_model.try(&.fit(list)) || list
      list = with_results_in_place(CodeExecution.for_model(with_skill_listing(list)))
      @provider.preprocess_messages(list, model: @model, protocol: @protocol,
        unsupported_attachment: unsupported_attachment_handler)
    end

    private def with_skill_listing(list : Array(Message)) : Array(Message)
      loader = @skill_loader
      return list if skills.empty? || loader.nil?

      index = list.index { |message| message.role != "system" } || list.size
      list.dup.insert(index, Message.new(role: :system, content: loader.listing))
    end

    private def build_skill_loader : Skill::Loader
      Skill::Loader.new(skills: -> { @skills }, code_execution: -> { !@code_execution_tool.nil? })
    end

    private def context_budget_for_model : ContextBudget?
      budget = @context_budget
      return unless budget

      ContextBudget.new(budget, @model.context_window).tap do |context_budget|
        warn_about_unknown_window unless context_budget.window? || @context_budget_warned
      end
    end

    private def warn_about_unknown_window : Nil
      @context_budget_warned = true
      CrystalLLM.logger.warn do
        "CrystalLLM has no context window for #{@model.id}, so this chat's context budget does " \
        "nothing. Pass window: to with_context_budget."
      end
    end

    # The callbacks run first, then the chat's files describe the
    # attachment (`FileReferences#describe`), and with code execution, what
    # none of them replaced is described where code finds it
    # (`CodeExecution.describer`).
    private def unsupported_attachment_handler : Protocol::UnsupportedAttachmentHandler?
      callbacks = @callbacks.unsupported_attachment
      if references = @file_references
        callbacks = callbacks + [Protocol::UnsupportedAttachmentHandler.new { |attachment|
          references.describe(attachment, @config).as(Attachment?)
        }]
      end
      return if callbacks.empty? && !@code_execution

      describe = attachment_describer
      Protocol::UnsupportedAttachmentHandler.new do |attachment|
        unless @attachment_replacements[attachment]?
          replacement = nil.as(Attachment?)
          callbacks.each do |handler|
            replacement = handler.call(attachment)
            break if replacement
          end
          @attachment_replacements[attachment] = replacement
        end
        @attachment_replacements[attachment]? || describe.call(attachment)
      end
    end

    private def attachment_describer : Proc(Attachment, Attachment?)
      return ->(_attachment : Attachment) { nil.as(Attachment?) } unless @code_execution

      CodeExecution.describer(messages)
    end

    # A process that dies mid-round leaves a blank assistant placeholder,
    # or tool calls without results, and providers refuse both. A request
    # leaves blank messages out and answers the calls of a round the
    # conversation moved past as unfinished. The latest round stays as it
    # is: the loop runs its calls or waits on them.
    private def request_history(list : Array(Message)) : Array(Message)
      kept = list.reject { |message| blank_response?(message) }
      answered = kept.compact_map { |message| message.tool_call_id if message.tool_result? }
      current = latest_response(kept)
      history = [] of Message
      kept.slice_before { |message| !message.tool_result? }.each do |round|
        response = round.first
        history.concat(round)
        abandoned = response.tool_call? && !response.same?(current)
        history.concat(unfinished_results(response, answered)) if abandoned
      end
      history
    end

    private def unfinished_results(response : Message, answered : Array(String)) : Array(Message)
      response.tool_calls.reject { |tool_call| answered.includes?(tool_call.id) }
        .map { |tool_call| unfinished_result(tool_call) }
    end

    # A call *interrupted* after it started may have done its work, so the
    # model hears it may have partly run, as for an MCP call that broke off.
    private def unfinished_result(tool_call : ToolCall, *, interrupted : Bool = false) : Message
      content = UNFINISHED_TOOL_RESULT
      content = {"error" => "The tool call did not finish. #{MCP::Outages::PARTLY_RUN}"}.to_json if interrupted
      (tool_call.remote? ? remote_refusal(tool_call) : nil) ||
        Message.new(role: :tool, content: content, tool_call_id: tool_call.id,
          provider_call_id: tool_call.provider_call_id)
    end

    # A provider-executed call is closed with the refusal its provider
    # expects. Another provider takes it as an ordinary tool call.
    private def remote_refusal(tool_call : ToolCall) : Message?
      @provider.tool_approval_response(tool_call, approved: false, model: @model, protocol: @protocol)
    rescue Error
      nil
    end

    private def provider_completion(*, usage_recorder : Protocol::UsageRecorder,
                                    progress_recorder : Protocol::ProgressRecorder? = nil,
                                    stream_tracker : Protocol::ChunkHandler? = nil,
                                    on_request : Proc(Nil),
                                    on_chunk : Protocol::ChunkHandler?) : Message
      raise_if_cancelled!
      check_requested_tool_choice

      request_messages = with_mcp_outages(preprocessed_messages)
      tool_call_ids = ToolCallIds.new
      streamed = false
      tracker = Protocol::ChunkHandler.new do |chunk|
        streamed = true
        stream_tracker.try(&.call(chunk))
        nil
      end
      handler = wrap_streaming_block(tool_call_ids: tool_call_ids, stream_tracker: tracker, on_chunk: on_chunk)
      on_request.call

      sent = request_messages
      any_streamed = Proc(Bool).new { streamed }
      response = noting_refusal(any_streamed) do
        replacing_missing_uploads(request_messages, any_streamed) do |sent_messages|
          sent = sent_messages
          cancellable_request do
            @provider.complete(
              sent_messages,
              tools: request_tools,
              provider_tools: @provider_tools,
              tool_prefs: request_tool_prefs,
              temperature: @temperature,
              max_output_tokens: @max_output_tokens,
              model: @model,
              provider_options: Support::Utils.deep_dup(@provider_options),
              headers: @headers,
              schema: @schema,
              thinking: resolved_thinking,
              citations: @citations,
              caching: request_caching,
              compaction: server_compaction,
              end_user: @end_user,
              protocol: @protocol,
              before_request: @callbacks.before_request,
              usage_recorder: usage_recorder,
              progress_recorder: progress_recorder,
              on_chunk: handler
            )
          end
        end
      end
      @file_references.try(&.record_shown(sent))
      tool_call_ids.assign(response)
    end

    # Remembers the error of a request the provider refused as too long
    # before anything streamed.
    private def noting_refusal(streamed : Proc(Bool), & : -> Message) : Message
      yield
    rescue error : ContextLengthExceededError
      @provider_refusal = error if error.response && !streamed.call
      raise error
    end

    private def provider_compaction : Message
      usage_recorder = Protocol::UsageRecorder.new do |entry|
        record_usage_entry(entry)
        nil
      end
      replacing_missing_uploads(preprocessed_messages, Proc(Bool).new { false }) do |sent_messages|
        cancellable_request do
          @provider.compact(
            sent_messages, model: @model, protocol: @protocol,
            headers: @headers, before_request: @callbacks.before_request,
            usage_recorder: usage_recorder
          )
        end
      end
    end

    # The options of `with_compaction`, empty when it is off.
    private def compaction_options : Hash(String, JSON::Any)
      @compaction.as?(Hash(String, JSON::Any)) || {} of String => JSON::Any
    end

    # What a request gets of `compaction`: the options, or nothing when it
    # is off or CrystalLLM writes the summary itself.
    private def server_compaction : Hash(String, JSON::Any)?
      compaction = @compaction.as?(Hash(String, JSON::Any))
      return if compaction.nil? || compaction.has_key?("model")

      compaction if @provider.server_compaction?(compaction, model: @model, protocol: @protocol)
    end

    private def manual_compaction?(options : Hash(String, JSON::Any)) : Bool
      @provider.manual_compaction?(options, model: @model, protocol: @protocol)
    end

    private def generate_on_model(on_chunk : Protocol::ChunkHandler?) : Message
      return generate_once(on_chunk: on_chunk) if fallbacks.empty? && !@drop_unsupported

      with_model_restored { generate_with_fallbacks(on_chunk) }
    end

    # A request the provider refuses as too long is sent once more after
    # CrystalLLM compacts everything before the latest turn. The first
    # refusal is what the caller hears about when there is nothing to
    # compact or the request is still too long. Nothing streamed before a
    # refusal. Only the provider's own refusal counts: a response it sent
    # back before anything streamed. The same error from a callback, a
    # `before_request` hook, or a stream block is the caller's to handle.
    private def compacting_when_too_long(& : -> Message) : Message
      @provider_refusal = nil
      begin
        yield
      rescue error : ContextLengthExceededError
        raise error unless error.same?(@provider_refusal) && compacted_after_refusal?

        begin
          yield
        rescue ContextLengthExceededError
          raise error
        end
      end
    end

    private def compacted_after_refusal? : Bool
      return false unless @compaction.is_a?(Hash) && !server_compaction

      count = messages.size
      begin
        !summarize_context(summarizer, latest_only: true, in_place: false).nil?
      rescue error : Error
        raise error if callers_error?(error, count)

        CrystalLLM.logger.warn do
          "CrystalLLM could not compact a conversation the provider refused as too long (#{error.class})"
        end
        false
      end
    end

    private def summarizer(options : Hash(String, JSON::Any) = compaction_options) : Compaction
      stored_path = Proc(Attachment, String?).new { |attachment| stored_path(attachment) }
      Compaction.new(options, @model, stored_path: stored_path, keep: open_background_messages)
    end

    # Where an attachment is in the chat's files, for a summary to name.
    private def stored_path(attachment : Attachment) : String?
      @file_references.try(&.store_attachment(attachment).path)
    rescue error : CancelledError
      raise error
    rescue error : Exception
      CrystalLLM.logger.warn { "CrystalLLM could not name an attachment's place in the chat's files (#{error.class})" }
      nil
    end

    # Compacts once the last measured response says it is due: at the
    # edges of a turn, before the answer when the turn starts above the
    # threshold and after it, and *between_rounds* of a turn, once every
    # tool call has its result. Between rounds, leaving out the results
    # the model already answered from comes first, and the turns before
    # the running one are summarized only when that is not enough. A
    # cancel before the answer stops the turn, as it would during the
    # answer; after it, the turn keeps its answer, only the summary is
    # dropped, and it returns false, so steering stays queued.
    private def compact_when_due(*, before_answer : Bool = false, between_rounds : Bool = false) : Message | Bool | Nil
      return unless compaction_edge?(between_rounds)

      compaction = summarizer
      return warn_about_unknown_threshold unless compaction.threshold
      return unless compaction.due?(messages)

      count = messages.size
      begin
        summarize_context(compaction, mask_first: between_rounds)
      rescue CostLimitError
        nil
      rescue error : CancelledError
        raise error if before_answer || between_rounds

        false
      rescue error : Error
        raise error if callers_error?(error, count)

        CrystalLLM.logger.warn do
          "CrystalLLM could not compact the conversation (#{error.class}); the next turn tries again"
        end
        nil
      end
    end

    # An error a callback raised, or one raised once the summary is stored,
    # did not come from writing it, so it is the caller's to handle.
    private def callers_error?(error : Exception, count : Int32) : Bool
      return true if error.same?(@callback_error)

      messages.skip(count).any? { |message| Compaction.summary?(message) }
    end

    private def warn_about_unknown_threshold : Nil
      return if @compaction_warned

      @compaction_warned = true
      CrystalLLM.logger.warn do
        "CrystalLLM has no context window for #{@model.id}, so this chat never compacts. " \
        "Pass at: to with_compaction."
      end
    end

    private def turn_edge? : Bool
      return false if pending_tool_response

      answered? || last_conversation_message.try(&.role) == "user"
    end

    private def round_edge? : Bool
      pending_tool_response.nil? && last_conversation_message.try(&.tool_result?) == true
    end

    private def compaction_edge?(between_rounds : Bool) : Bool
      @compaction.is_a?(Hash) && !server_compaction && (between_rounds ? round_edge? : turn_edge?)
    end

    # The model that writes a summary, with its provider and the protocol
    # it is asked over.
    #
    # :nodoc:
    alias SummaryWriter = {Model, Provider, String?}

    private def summarize_context(compaction : Compaction, *, latest_only : Bool = false, mask_first : Bool = false,
                                  in_place : Bool = true) : Message?
      plan = compaction.plan(messages, latest_only: latest_only, mask_first: mask_first)
      return unless plan
      return leave_out_results(compaction, plan) if plan.covered.empty?

      queue = fallbacks.dup
      stand_in = compaction.summary_model.nil? ? resumed_summary_writer(queue) : nil
      writer = stand_in || summary_model(compaction.summary_model)
      in_place &&= stand_in.nil?
      usage_start = usage_entries.size
      CrystalLLM.instrument("compaction.crystal_llm", summary_payload(writer), config: @config) do |event|
        response, writer, fallback = summary_with_fallbacks(compaction, plan, writer, queue: queue, in_place: in_place)
        event.merge!(summary_writer_payload(writer))
        result = compaction.summary(response, writer[1].slug, plan)
        result.stood_in(model: response.model, provider: writer[1].slug) if stand_in || fallback
        recorded_by(fallback) do
          recording_compaction { record_generated_message(result, usage_start, keep_unfinished: true) }
          record_completion_event(event, result)
        end
        finish_fallback(fallback, response: result)
        result
      end
    rescue error : CancelledError
      @cancelled = false
      raise error
    end

    # As for an answer, a message callback that raises still finishes the
    # fallback, with the response once it is stored.
    private def recorded_by(fallback : Fallback?, &) : Nil
      outer = @generated_response
      @generated_response = nil
      begin
        yield
      rescue error : Exception
        finish_failed_attempt(fallback, error: error, response: @generated_response)
        raise error
      ensure
        @generated_response = outer
      end
    end

    private def summary_with_fallbacks(compaction : Compaction, plan : Compaction::Plan, writer : SummaryWriter, *,
                                       queue : Array(Fallback), in_place : Bool) : {Message, SummaryWriter, Fallback?}
      attempt = 0
      fallback = nil.as(Fallback?)
      loop do
        response = begin
          with_fallback_ready(queue) do
            write_summary(compaction, plan, writer, in_place: in_place && fallback.nil?, queue: queue)
          end
        rescue error : Exception
          finish_fallback(fallback, fallback_error: error)
          raise error unless fallback_error?(error)

          attempt += 1
          fallback, writer = next_summary_writer(queue, error, from: writer[0], attempt: attempt) || raise error
          nil
        end
        return {response, writer, fallback} if response
      end
    end

    private def write_summary(compaction : Compaction, plan : Compaction::Plan, writer : SummaryWriter, *,
                              in_place : Bool, queue : Array(Fallback)) : Message
      model, provider, protocol = writer
      response = in_place && own_model?(model, provider) ? summarized_in_place(compaction, plan, queue) : nil
      return response if response

      raise_if_cost_spent!
      summary_completion(compaction, plan, model: model, provider: provider, protocol: protocol)
    end

    private def resumed_summary_writer(queue : Array(Fallback)) : SummaryWriter?
      stand_in = @stand_ins.try(&.last?)
      return unless stand_in

      index = queue.index(&.same?(stand_in))
      return unless index

      queue.shift(index + 1)
      summary_writer(stand_in)
    end

    private def next_summary_writer(queue : Array(Fallback), error : Exception, *, from : Model,
                                    attempt : Int32) : {Fallback, SummaryWriter}?
      found = Fallback.next_usable(queue) { |fallback| summary_writer(fallback) }
      return unless found

      raise_if_cost_spent!(error)
      fallback, writer = found
      fallback = fallback.with_attempt(chat: self, error: error, from: from, to: writer[0], attempt: attempt,
        streaming: false, chunks_yielded: false)
      run_fallback_callbacks(@callbacks.before_fallback, fallback)
      {fallback, writer}
    end

    # Drops the fallbacks at the front of *queue* that can't be used, as
    # `Fallback.next_usable` would, so each is reported once.
    private def usable_fallback_left?(queue : Array(Fallback)) : Bool
      until queue.empty? || usable_summary_writer?(queue.first)
        queue.shift
      end
      !queue.empty?
    end

    private def usable_summary_writer?(fallback : Fallback) : Bool
      summary_writer(fallback)
      true
    rescue error : ModelNotFoundError | ConfigurationError
      CrystalLLM.logger.warn { "CrystalLLM skipped fallback #{fallback.id}: #{error.message}" }
      false
    end

    private def summary_writer(fallback : Fallback) : SummaryWriter
      if model = fallback.model
        provider = Provider.resolve!(model.provider).new(@config).as(Provider)
      else
        model, provider = Chat.resolve_model(@config, fallback.id, fallback.provider, false)
      end
      {model, provider, provider.slug == @provider.slug ? @protocol : nil}
    end

    # Records what the turns kept leave out, with no summary to write.
    # Returns nil: no summary was written, so nothing pauses on it.
    private def leave_out_results(compaction : Compaction, plan : Compaction::Plan) : Nil
      usage_start = usage_entries.size
      CrystalLLM.instrument("compaction.crystal_llm", instrumentation_payload(streaming: false),
        config: @config) do |event|
        result = compaction.leaving_out(messages, plan)
        recording_compaction { record_generated_message(result, usage_start, keep_unfinished: true) }
        record_completion_event(event, result)
      end
      nil
    end

    # The event names the model that writes the summary, which can differ
    # from the chat's.
    private def summary_payload(writer : SummaryWriter) : Support::Instrumentation::Payload
      payload = instrumentation_payload(streaming: false)
      payload.merge!(summary_writer_payload(writer))
      payload["cost"] = Cost.new(tokens: Tokens.new, model: writer[0])
      payload
    end

    private def summary_writer_payload(writer : SummaryWriter) : Support::Instrumentation::Payload
      model, provider, _ = writer
      payload = Support::Instrumentation::Payload.new
      payload["provider"] = provider.slug
      payload["provider_class"] = provider.name
      payload["model"] = model.id
      payload["model_info"] = model
      payload
    end

    # A model named by an alias resolves on its own to another id than the
    # chat's, which was resolved on the chat's provider.
    private def own_model?(model : Model, provider : Provider) : Bool
      return false unless provider.slug == @provider.slug
      return true if model.id == @model.id

      Chat.resolve_model(@config, model.id, provider.slug, false)[0].id == @model.id
    rescue ModelNotFoundError
      false
    end

    # With the chat's own model, the summary is asked for at the end of the
    # request the chat would send next, with the same instructions, tools,
    # and messages, so it reads the provider's prompt cache. A reply that
    # calls a tool, has no text, or fails gives nil, and the summary is
    # written from a transcript instead. A forced tool choice would make
    # the model call a tool, so it goes to the transcript at once.
    private def summarized_in_place(compaction : Compaction, plan : Compaction::Plan,
                                    queue : Array(Fallback)) : Message?
      return if forced_tool_choice?

      response = in_place_completion(compaction, plan)
      return response if compaction.finished?(response)

      CrystalLLM.logger.info { "CrystalLLM wrote no summary in place, so it writes one from a transcript" }
      nil
    rescue error : Error
      raise error if fallback_error?(error) && usable_fallback_left?(queue)

      CrystalLLM.logger.info do
        "CrystalLLM could not write a summary in place (#{error.class}), so it writes one from a transcript"
      end
      nil
    end

    private def in_place_completion(compaction : Compaction, plan : Compaction::Plan) : Message
      request = preprocessed_messages(messages + [compaction.ask_in_place(messages, plan)])
      cancellable_request do
        @provider.complete(
          request,
          tools: request_tools,
          provider_tools: @provider_tools,
          tool_prefs: request_tool_prefs,
          temperature: @temperature,
          model: @model,
          max_output_tokens: compaction.output_room(@model.context_window),
          provider_options: Support::Utils.deep_dup(@provider_options),
          headers: @headers,
          thinking: resolved_thinking,
          citations: @citations,
          caching: request_caching,
          end_user: @end_user,
          protocol: @protocol,
          before_request: @callbacks.before_request,
          usage_recorder: summary_usage_recorder,
          on_chunk: Protocol::ChunkHandler.new { |_chunk| }
        )
      end
    end

    private def summary_usage_recorder : Protocol::UsageRecorder
      Protocol::UsageRecorder.new do |entry|
        record_usage_entry(entry)
        nil
      end
    end

    private def left_out_as_answered(covered : Array(Message)) : Array(Message)
      budget = context_budget_for_model
      return covered unless budget

      view = Compaction.view(messages)
      stored = Compaction.sources(messages)
      sources = ({} of Message => Message).compare_by_identity
      view.each_with_index { |message, index| sources[message] = stored[index] }
      sent = request_history(view)
      fits = budget.fit(sent)
      fitted = ({} of Message => Message).compare_by_identity
      sent.each_with_index { |message, index| fitted[sources.fetch(message, message)] = fits[index] }
      covered.map { |message| fitted.fetch(message, message) }
    end

    # Streamed, so a long summary keeps the connection alive, and capped at
    # the room the summary was given. Headers from `with_headers` go only to
    # the chat's own provider: they can carry a gateway's credential.
    private def summary_completion(compaction : Compaction, plan : Compaction::Plan, *, model : Model,
                                   provider : Provider, protocol : String?) : Message
      window = model.context_window
      request = compaction.request(messages, left_out_as_answered(plan.covered), window: window)
      cancellable_request do
        provider.complete(
          request,
          tools: {} of String => Tool,
          temperature: nil,
          model: model,
          protocol: protocol,
          headers: provider.slug == @provider.slug ? @headers : {} of String => String,
          max_output_tokens: compaction.output_room(window),
          before_request: @callbacks.before_request,
          usage_recorder: summary_usage_recorder,
          on_chunk: Protocol::ChunkHandler.new { |_chunk| }
        )
      end
    end

    # A persistence layer reads `compacting?` to mark the record it creates
    # for the message, before it is broadcast.
    private def recording_compaction(&) : Nil
      @compacting = true
      begin
        yield
      ensure
        @compacting = false
      end
    end

    private def summary_model(model : JSON::Any?) : SummaryWriter
      return {@model, @provider, @protocol} if model.nil?

      id = model.as_s? || model["id"].as_s
      provider = model.as_h?.try(&.["provider"]?).try(&.as_s?)
      resolved, resolved_provider = Chat.resolve_model(@config, id, provider, false)
      {resolved, resolved_provider, nil}
    end

    # A provider can delete a file CrystalLLM uploaded for an attachment. A
    # request that fails over such a file before streaming anything uploads
    # the file again and runs once more; one that streamed is not repeated.
    private def replacing_missing_uploads(request_messages : Array(Message), streamed : Proc(Bool),
                                          & : Array(Message) -> Message) : Message
      begin
        return yield request_messages
      rescue error : Error
        raise error if streamed.call || discard_missing_uploads(error).empty?
      end

      yield preprocessed_messages
    end

    private def discard_missing_uploads(error : Error) : Array(UploadedFile)
      upload_messages = messages.map do |message|
        replacements = message.attachments.compact_map { |attachment| @attachment_replacements[attachment]? }
        message.with_attachments(message.attachments + replacements)
      end
      @provider.discard_missing_uploads(upload_messages, error, model: @model, protocol: @protocol)
    end

    private def record_usage_entry(entry : Accounting::Usage::Entry) : Accounting::Usage::Entry
      usage_entries << entry
      @run.record_usage(entry)
      entry
    end

    private def link_completion_usage(response : Message, usage_start : Int32, resumed : Message? = nil) : Nil
      earlier = resumed ? resumed.crystal_llm_usage_entries : [] of Accounting::Usage::Entry
      response.crystal_llm_usage_entries = earlier + usage_entries.skip(usage_start)
    end

    private def record_out_of_band_usage(response : Message) : Accounting::Usage::Entry
      entry = Accounting::Usage::Entry.new(
        operation: :chat,
        provider: @provider.slug,
        model: response.model || @model.id,
        status: :succeeded,
        tokens: response.tokens,
        cost: response.cost,
        message: response,
        owner: Accounting::Usage.owner,
        workflow: Accounting::Usage.workflow
      )
      response.crystal_llm_usage_entries = [entry]
      Accounting::Usage.instrument(entry, config: @config)
      record_usage_entry(entry)
    end

    private def wrap_streaming_block(*, tool_call_ids : ToolCallIds, stream_tracker : Protocol::ChunkHandler?,
                                     on_chunk : Protocol::ChunkHandler?) : Protocol::ChunkHandler?
      return nil unless on_chunk

      run_before_message
      index = -1
      answer = IO::Memory.new

      Protocol::ChunkHandler.new do |chunk|
        raise_if_cancelled!
        chunk = tool_call_ids.assign(chunk).as(CrystalLLM::Chunk)
        chunk.index = (index += 1)
        chunk.content.try { |content| answer << content }
        chunk.answer_so_far(answer)
        stream_tracker.try(&.call(chunk))
        on_chunk.call(chunk)
        raise_if_cancelled!
        nil
      end
    end

    private def execute_pending_tool_calls(response : Message) : Nil
      raise_if_cancelled!

      capped = capped_tool_call_ids(response)
      pending = calls_by_id(pending_tool_calls(response)).reject { |id, _| capped.includes?(id) }
      server_calls = pending.select { |_, call| call.remote? }
      local_calls = pending.reject { |_, call| call.remote? }
      decisions = {} of String? => Bool
      server_calls.each do |id, tool_call|
        decision = approval_decision(nil, tool_call)
        decisions[id] = decision unless decision.nil?
      end
      executable, denied = partition_pending_tool_calls(local_calls)
      running = {} of String? => ToolCall
      executable.each { |id, tool_call| running[id] = tool_call unless exclusive_blocked?(tool_call, running) }
      executable = running
      claimed = claim_tool_calls(executable, server_calls.select(decisions.keys).merge(denied))
      answer_claimed_tool_calls(claimed, server_calls, decisions, executable, denied)
      answer_capped_tool_calls(response)
      clear_tool_choice if forced_tool_choice?
    end

    private def calls_by_id(calls : ToolCall::Collection) : Hash(String?, ToolCall)
      by_id = {} of String? => ToolCall
      calls.each { |call| by_id[call.id] = call }
      by_id
    end

    private def answer_capped_tool_calls(response : Message) : Nil
      capped = nil.as(Hash(String?, ToolCall)?) # ameba:disable Lint/UselessAssign
      begin
        capped = unanswered_capped_tool_calls(response)
        capped.each_value do |tool_call|
          raise_if_cancelled!
          run_before_message
          add_tool_result_message(tool_call, error_result(capped_tool_call_error))
        end
      ensure
        if capped && !capped.empty? && unanswered_capped_tool_calls(response).empty?
          instrument_capped_tool_calls(response)
        end
      end
    end

    private def unanswered_capped_tool_calls(response : Message) : Hash(String?, ToolCall)
      capped = capped_tool_call_ids(response)
      calls_by_id(pending_tool_calls(response)).select { |id, _| capped.includes?(id) }
    end

    private def capped_tool_call_ids(response : Message?) : Array(String?)
      cap = @tool_call_cap
      return [] of String? unless cap && response

      cappable_tool_calls(response).skip(cap).map(&.id)
    end

    # A call that closes a sequence answers the provider's native call for
    # the calls before it, so it runs whatever the cap.
    private def cappable_tool_calls(response : Message) : Array(ToolCall)
      response.tool_calls.values.reject do |tool_call|
        tool_call.remote? || closes_tool_sequence?(tool_call, response)
      end
    end

    private def capped_tool_call?(tool_call : ToolCall) : Bool
      return false unless @tool_call_cap

      response = messages.reverse_each.find(&.tool_calls.has_key?(tool_call.id))
      capped_tool_call_ids(response).includes?(tool_call.id)
    end

    private def capped_tool_call_error : String
      "This call didn't run: too many tool calls in one answer (#{@tool_call_cap} at most). " \
      "Continue step by step, a few calls at a time."
    end

    private def instrument_capped_tool_calls(response : Message) : Nil
      cap = @tool_call_cap || 0
      requested = cappable_tool_calls(response).size
      payload = Support::Instrumentation::Payload.new
      payload["chat"] = self
      payload["provider"] = response.provider || @provider.slug
      payload["model"] = response.model_id || @model.id
      payload["requested"] = requested
      payload["allowed"] = cap
      payload["capped"] = requested - cap
      @run.chat_id.try { |chat_id| payload["chat_id"] = chat_id }
      CrystalLLM.instrument("tool_calls_capped.crystal_llm", agent_fields(payload), config: @config)
    end

    private def answer_claimed_tool_calls(claimed : Array(String?), server_calls : Hash(String?, ToolCall),
                                          decisions : Hash(String?, Bool), executable : Hash(String?, ToolCall),
                                          denied : Hash(String?, ToolCall)) : Nil
      finished = false
      stopped_by = nil.as(Exception?)
      begin
        respond_to_tool_approvals(server_calls.select(claimed), decisions)
        deny_tool_calls(denied.select(claimed))
        runnable = answer_interrupted_tool_calls(executable.select(claimed))
        if concurrency && @tool_call_state.concurrent? && executable.values.none? { |tool_call| ordered?(tool_call) }
          handle_concurrent_tool_calls(runnable)
        else
          handle_sequential_tool_calls(runnable)
        end
        finished = true
      rescue error : Exception
        stopped_by = error
        raise error
      ensure
        @tool_call_state.release(claimed, stopped_by, finished: finished)
      end
    end

    # A call that had started in a process that stopped before saving its
    # result may have done its work, so it doesn't run again: the model
    # reads that it was interrupted and decides what to do. A call that
    # paused for an answer carries on as usual. Returns the calls left to
    # run.
    private def answer_interrupted_tool_calls(tool_calls : Hash(String?, ToolCall)) : Hash(String?, ToolCall)
      runnable = {} of String? => ToolCall
      tool_calls.each do |id, tool_call|
        if @tool_call_state.interrupted?(tool_call) && !tool_call_input(tool_call)
          run_before_message
          run_after_message(add_message(unfinished_result(tool_call, interrupted: true)))
        else
          runnable[id] = tool_call
        end
      end
      runnable
    end

    private def claim_tool_calls(executable : Hash(String?, ToolCall),
                                 answered : Hash(String?, ToolCall)) : Array(String?)
      requested = executable.keys + answered.keys
      @tool_call_state.claim(requested, executing: executable.keys) do
        leases = {} of ToolCall => Int32 | Float64
        executable.each_value { |tool_call| leases[tool_call] = max_run_time_for(tool_call) }
        answered.each_value { |tool_call| leases[tool_call] = @config.max_run_time }
        leases
      end
    end

    private def max_run_time_for(tool_call : ToolCall) : Int32 | Float64
      tool_for(tool_call).try(&.max_run_time) || @config.max_run_time
    end

    private def running_elsewhere?(tool_call : ToolCall) : Bool
      @tool_call_state.running_elsewhere?(tool_call)
    end

    private def respond_to_tool_approvals(tool_calls : Hash(String?, ToolCall),
                                          decisions : Hash(String?, Bool)) : Nil
      tool_calls.each do |id, tool_call|
        decision = decisions[id]
        raise_if_cancelled!
        run_before_message
        note = decision ? nil : decline_note(tool_call).try { |declined| note_text(declined) }
        response = @provider.tool_approval_response(tool_call, approved: decision, model: @model,
          protocol: @protocol, note: note)
        message = add_message(response)
        run_after_message(message)
      end
    end

    private def partition_pending_tool_calls(pending : Hash(String?, ToolCall)) : {Hash(String?, ToolCall), Hash(String?, ToolCall)}
      partition_tool_sequences(pending)
    end

    private def execution_decision(tool_call : ToolCall) : Bool?
      return false if tool_call.malformed_arguments?

      tool = tool_for(tool_call)
      return approval_decision(tool, tool_call) if tool && tool.requires_approval?(effective_tool_call(tool_call))

      !@tool_call_state.denied?(tool_call)
    end

    private def deny_tool_calls(tool_calls : Hash(String?, ToolCall)) : Nil
      tool_calls.each_value do |tool_call|
        raise_if_cancelled!
        run_before_message
        add_tool_result_message(tool_call, refusal(tool_call))
      end
    end

    private def refusal(tool_call : ToolCall) : ToolResult
      note = tool_call.malformed_arguments? ? nil : decline_note(tool_call)
      return note if note && note.as_h?

      error_result(refusal_error(tool_call, note.try { |text| note_text(text) }))
    end

    private def refusal_error(tool_call : ToolCall, note : String?) : String
      name = tool_call.name
      return note || "The user denied the #{name} tool call." unless tool_call.malformed_arguments?

      "The arguments for #{name} were #{tool_call.malformed_arguments_problem}. Call #{name} again with a JSON object."
    end

    private def error_result(message : String) : JSON::Any
      JSON::Any.new({"error" => JSON::Any.new(message)})
    end

    private def record_tool_call_decision(tool_call : ToolCall | String, decision : Bool) : self
      id = tool_call.is_a?(ToolCall) ? tool_call.id : tool_call
      @tool_call_state.record_decision(id, decision)
      self
    end

    # A `run_code` call that asks for another sandbox is approved one call
    # at a time, so a remembered approval never applies to it.
    private def approval_decision(tool : Tool?, tool_call : ToolCall) : Bool?
      return false if tool_call.malformed_arguments?

      decision = tool_call_approval(tool, tool_call)
      return decision unless decision.nil?
      return if tool.is_a?(CodeExecution)

      remembered_tool?(tool_call) ? true : nil
    end

    private def remembered_tool?(call : ToolCall) : Bool
      @tool_call_state.remembered?(call)
    end

    private def remembered_tool_identity(tool_call : ToolCall | String) : ToolCallState::Identity
      ToolCallState.remembered_identity(known_tool_call(tool_call))
    end

    private def approvable_arguments(tool_call : ToolCall | String,
                                     arguments : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)?
      return if arguments.nil?

      call = known_tool_call(tool_call)
      ToolCallState.started_call!(call) if tool_call_started?(call)
      ToolCallState.approved_arguments(call, arguments)
    end

    private def record_approved_arguments(tool_call : ToolCall | String,
                                          arguments : Hash(String, JSON::Any)?) : Nil
      id = tool_call.is_a?(ToolCall) ? tool_call.id : tool_call
      call = find_tool_call(id)
      return if arguments.nil? && call && tool_call_started?(call)

      @tool_call_state.record_approved_arguments(id, arguments)
    end

    private def tool_call_started?(tool_call : ToolCall) : Bool
      @tool_call_state.started?(tool_call) || !tool_call_input(tool_call).nil?
    end

    private def known_tool_call(tool_call : ToolCall | String) : ToolCall
      call = tool_call.is_a?(ToolCall) ? tool_call : find_tool_call(tool_call)
      call || raise ArgumentError.new("Unknown tool call: #{tool_call.inspect}")
    end

    private def tool_call_answered?(tool_call : ToolCall | String) : Bool
      id = tool_call.is_a?(ToolCall) ? tool_call.id : tool_call
      messages.any? { |message| message.tool_result? && message.tool_call_id == id }
    end

    private def find_tool_call(id : String?) : ToolCall?
      messages.reverse_each do |message|
        call = message.tool_calls[id]
        return call if call
      end
      nil
    end

    # Spends the one approval a `run_code` call's escalation has.
    private def escalation_approved?(tool_call : ToolCall?) : Bool
      return false if tool_call.nil? || @tool_call_state.escalation_spent?(tool_call)

      @tool_call_state.spend_escalation(tool_call)
      tool_call_approval(nil, tool_call) == true
    end

    private def tool_call_approval(tool : Tool?, tool_call : ToolCall) : Bool?
      if resolver = tool.try(&.approval_resolver)
        return resolver.call(effective_tool_call(tool_call))
      end

      @tool_call_state.decision(tool_call)
    end

    private def handle_sequential_tool_calls(tool_calls : Hash(String?, ToolCall)) : Nil
      tool_calls.each_value do |tool_call|
        next if sequence_blocked?(tool_call) || exclusive_blocked?(tool_call)

        raise_if_cancelled!
        result = skipped_outcome(tool_call) || execute_tool_with_callbacks(tool_call)
        next if result.is_a?(Paused)

        run_before_message
        add_tool_result_message(tool_call, result)
      end
    end

    private def skipped_outcome(tool_call : ToolCall) : ToolOutcome?
      skipped_result(tool_call).try { |result| JSON::Any.new(result).as(ToolOutcome) }
    end

    private def handle_concurrent_tool_calls(tool_calls : Hash(String?, ToolCall)) : Nil
      mode = concurrency
      return unless mode

      exclusive = Proc(ToolCall, Bool).new { |tool_call| exclusive_call?(tool_call) }
      paused = Proc(ToolOutcome, Bool).new { |result| result.is_a?(Paused) }
      on_result = Proc(ToolCall, ToolOutcome, Nil).new do |tool_call, result|
        unless result.is_a?(Paused)
          run_before_message
          add_tool_result_message(tool_call, result)
        end
        nil
      end
      ToolConcurrency.run(mode, tool_calls, exclusive: exclusive, paused: paused, workers: @tool_workers,
        on_result: on_result, config: @config) do |tool_call|
        execute_tool_with_callbacks(tool_call).as(ToolOutcome)
      end
    end

    private def execute_tool_with_callbacks(tool_call : ToolCall) : ToolOutcome
      raise_if_cancelled!
      @tool_call_state.started(tool_call)
      arguments = @tool_call_state.approved_arguments(tool_call)
      tool_call = tool_call.with_arguments(Support::Utils.deep_dup(arguments)) if arguments
      return error_result(edited_arguments_refusal(tool_call)) unless approved_to_run?(tool_call)

      note = arguments ? edited_arguments_note(tool_call) : nil
      run_callbacks { @callbacks.before_tool_call.each(&.call(tool_call)) }
      result = run_around_tool_call(tool_call) { execute_tool(tool_call) }
      return result if result.is_a?(Paused)

      content = result.is_a?(Tool::Halt | Tool::BackgroundResult) ? result.content : result
      run_callbacks { @callbacks.after_tool_result.each(&.call(content)) }
      note ? with_arguments_note(result, note) : result
    end

    # *tool_call* with the arguments it runs with: those a person approved,
    # or the model's.
    private def effective_tool_call(tool_call : ToolCall) : ToolCall
      arguments = @tool_call_state.approved_arguments(tool_call)
      arguments ? tool_call.with_arguments(Support::Utils.deep_dup(arguments)) : tool_call
    end

    # The arguments may have changed since the call was checked, in
    # another process that stored or cleared an edit, so the approval is
    # checked again on the ones the call runs with.
    private def approved_to_run?(tool_call : ToolCall) : Bool
      tool = tool_for(tool_call)
      return true unless tool && tool.requires_approval?(tool_call)

      approval_decision(tool, tool_call) == true
    end

    private def edited_arguments_refusal(tool_call : ToolCall) : String
      "The #{tool_call.name} call was not approved with the arguments #{tool_call.arguments.to_json}."
    end

    private def edited_arguments_note(tool_call : ToolCall) : String
      "The user approved this call with changed arguments: #{tool_call.arguments.to_json}"
    end

    # Keeps a structured result an object, so its error still parses, by
    # giving the note a field of its own, one the tool's result does not
    # use. Search results carry it as one more result, since some
    # providers take nothing else beside them.
    private def with_arguments_note(result : Tool::Content | Tool::Halt | Tool::BackgroundResult,
                                    note : String) : Tool::Content | Tool::Halt | Tool::BackgroundResult
      case result
      when Tool::Halt             then Tool::Halt.new(noted_arguments(result.content, note))
      when Tool::BackgroundResult then Tool::BackgroundResult.new(noted_arguments(result.content, note))
      else                             noted_arguments(result.as(Tool::Content), note)
      end
    end

    private def noted_arguments(result : Tool::Content, note : String) : Tool::Content
      if result.is_a?(SearchResults)
        approved = {"title" => JSON::Any.new("Approved arguments"), "text" => JSON::Any.new(note)}
        return SearchResults.new(result.results + [approved])
      end
      content = result.is_a?(JSON::Any) ? result.as_h? : nil
      return noted_content(result, [note]) unless content

      field = "arguments_note"
      while content.has_key?(field)
        field = "approved_#{field}"
      end
      JSON::Any.new(content.merge({field => JSON::Any.new(note)}))
    end

    private def run_around_tool_call(tool_call : ToolCall, &execute : -> ToolOutcome) : ToolOutcome
      ran = false
      result = error_result("The #{tool_call.name} call did not run.").as(ToolOutcome)
      chain = Proc(ToolOutcome).new do
        unless ran
          begin
            result = execute.call
          rescue error : Exception
            result = error_result(error.message || error.class.name).as(ToolOutcome)
            raise error
          end
        end
        ran = true
        result
      end
      @callbacks.around_tool_call.reverse_each do |callback|
        inner = chain
        chain = Proc(ToolOutcome).new do
          ran_inner = false
          run = Proc(ToolOutcome).new do
            ran_inner = true
            inner.call
          end
          answer = callback.call(tool_call, run)
          unless ran || ran_inner
            answer.call.try { |answered| result = answered }
          end
          result
        end
      end
      chain.call
    end

    private def tool_result_finish_reason(result : ToolResult) : String?
      case result
      when Tool::Halt             then "halted"
      when Tool::BackgroundResult then "background"
      end
    end

    # A result longer than the inline limit is saved in the chat's files
    # first (`FileReferences#spill`).
    #
    # The MCP::Result of an MCP tool with a UI stays on the message
    # (`Message#mcp_result`).
    private def add_tool_result_message(tool_call : ToolCall, result : ToolResult) : Message
      finish_reason = tool_result_finish_reason(result)
      result = result.content if result.is_a?(Tool::Halt | Tool::BackgroundResult)
      content, attachments = split_tool_result(result)
      content = bound_tool_result(tool_call, content)
      mcp_result = result.is_a?(MCP::Result) && result.ui_uri ? result : nil
      message = add_message(role: :tool, content: content, attachments: attachments, tool_call_id: tool_call.id,
        provider_call_id: tool_call.provider_call_id, mcp_result: mcp_result, finish_reason: finish_reason)
      run_after_message(message)
      message
    end

    # The header of a served skill stays whole: it is what gates `run_code`.
    private def bound_tool_result(tool_call : ToolCall, content : String) : String
      header = @skill_loader.try(&.served_header(tool_call, content))
      content = content.lchop(header) if header
      content = @file_references.try(&.spill(tool_for(tool_call), tool_call, content)) || content
      content = cap_tool_result(tool_call, content, reserved: header.to_s.size)
      header ? "#{header}#{content}" : content
    end

    private def cap_tool_result(tool_call : ToolCall, content : String, *, reserved : Int32) : String
      budget = context_budget_for_model
      return content if budget.nil? || tool_for(tool_call).is_a?(Tools::Search)

      budget.cap(content, reserved: reserved)
    end

    # The tool has run, so a result that cannot be sent goes back as an
    # error: raising would leave the call pending and run it again.
    private def split_tool_result(result : ToolResult) : {String, Array(Attachment)}
      Tool.split_result(result)
    rescue error : Exception
      Tool.split_result(error_result(error.message || error.class.name))
    end

    private def execute_tool(tool_call : ToolCall) : ToolOutcome
      tool = tool_for(tool_call)
      return error_result(unavailable_tool_error(tool_call.qualified_name)) if tool.nil?

      arguments = tool_call.arguments
      payload = Support::Instrumentation::Payload.new
      payload["chat"] = self
      payload["provider"] = @provider.slug
      payload["provider_class"] = @provider.name
      payload["model"] = @model.id
      payload["model_info"] = @model
      payload["tool"] = tool
      payload["tool_call"] = tool_call
      payload["tool_name"] = tool.name
      payload["tool_arguments"] = arguments
      payload["tool_call_id"] = tool_call.id
      agent_fields(payload)

      CrystalLLM.instrument("tool_call.crystal_llm", payload, config: @config) do |event|
        checkpoint = Proc(Nil).new { observe_cancellation }
        result = Support::Cancellation.nest(checkpoint) do
          Support::ProgressReporter.listen(progress_listener(tool_call)) { invoke_tool(tool, tool_call, arguments) }
        end
        unless result.is_a?(Paused)
          event["result"] = result
          event["result_content"] = result
        end
        event["result_class"] = result.class.name
        result
      end
    end

    # Names a few close tools rather than every tool, which can run to
    # thousands of characters in a chat with many.
    private def unavailable_tool_error(name : String) : String
      close = Support::SpellChecker.new(tools.keys).correct(name).first(3)
      message = "There is no tool named `#{name}`."
      message += " Did you mean #{close.join(", ") { |tool| "`#{tool}`" }}?" unless close.empty?
      message += " Find tools with `#{Tools::Search.tool_name}`." if tool_search_tool
      message
    end

    private def progress_listener(tool_call : ToolCall) : Proc(Progress, Nil)?
      callbacks = @callbacks.after_tool_progress
      return if callbacks.empty?

      Proc(Progress, Nil).new { |progress| run_callbacks { callbacks.each(&.call(tool_call, progress)) } }
    end

    # The mcp area adds its rescue of an MCP task's error here
    # (ruby_llm: `rescue MCP::TaskError`), which pauses a call whose task is
    # still alive.
    private def invoke_tool(tool : Tool, tool_call : ToolCall, arguments : Hash(String, JSON::Any)) : ToolOutcome
      input = tool_call_input(tool_call)
      result = Tool.asking(tool, input) do
        rescuing_tool(tool) do
          within_timeout(tool, tool_call, input) do
            if input
              tool.resume_call(input, arguments, tool_call: tool_call)
            else
              tool.call(arguments, tool_call: tool_call)
            end
          end
        end
      end
      return run_or_pause(tool, tool_call, result, input) if result.is_a?(Task)

      record_tool_call_input(tool_call, nil) if input && !@delivering
      with_decline_notes(result, input)
    rescue error : InputRequiredError
      notes = tool_call_input(tool_call).try(&.["notes"]?).try(&.as_a?) || [] of JSON::Any
      pause_tool_call(tool_call, error.to_h, notes.map { |note| note_text(note) })
    rescue error : MCP::TaskError
      pause_tool_call(tool_call, error.to_h, decline_notes(input)) if error.ends?(input)
      raise error
    end

    # The one place a tool's `Tool.rescue_from` handlers run, so they cover
    # every call a chat makes, whether the tool overrides `Tool#call` or
    # `Tool#execute`. A question or a cancellation is how a call pauses or
    # stops, not a failure, so it never reaches a handler; a handler may
    # end the turn with `Tool#halt`.
    private def rescuing_tool(tool : Tool, & : -> ToolResult) : ToolResult
      Tool.halting do
        yield
      rescue error : InputRequiredError | CancelledError | Tool::HaltSignal
        raise error
      rescue error : ToolTimeoutError
        tool.rescues?(error) ? tool.rescue_with_handler(error) : error_result(error.message.to_s)
      rescue error : Exception
        tool.rescue_with_handler(error)
      end
    end

    # What a tool run in a fiber of its own came to.
    private record TimedResult, value : ToolResult?, error : Exception?

    # Runs the block in a fiber of its own when the call has a timeout, and
    # stops waiting for it once the time is up. The call then stops at its
    # next checkpoint with a CancelledError, so the code it interrupts
    # cleans up as for a cancelled chat. Each call expires with an error of
    # its own, so a call nested inside another, as in a subagent, lets the
    # outer call's expiry through. Checking on a task an MCP server already
    # accepted is one request, not a run, so it keeps the task paused.
    private def within_timeout(tool : Tool, tool_call : ToolCall, input : Hash(String, JSON::Any)?,
                               &run : -> ToolResult) : ToolResult
      seconds = tool.timeout
      seconds = @tool_timeout if seconds.nil?
      return run.call if !seconds.is_a?(Int32 | Float64) || (tool.is_a?(MCP::Tool) && input.try(&.has_key?("task")))

      expiry = Support::Cancellation::Expired.new
      expired = false
      result = run_expiring(seconds, -> { raise expiry if expired }, -> { expired = true }, run)
      return result if result.is_a?(ToolResult)
      raise result if result && !result.same?(expiry)

      raise ToolTimeoutError.new("The #{tool_call.name} call ran past its #{seconds}-second timeout and was " \
                                 "stopped. #{MCP::Outages::PARTLY_RUN}")
    end

    # Runs *run* in a fiber with *checkpoint* watched, calling *expire* once
    # *seconds* passed. Returns its value or its error, or nil when it was
    # still running a moment after it expired.
    private def run_expiring(seconds : Int32 | Float64, checkpoint : Proc(Nil), expire : Proc(Nil),
                             run : Proc(ToolResult)) : ToolResult | Exception | Nil
      finished = Channel(TimedResult).new(1)
      around = Support::Cancellation::CHECKPOINT.get
      abandoned = nil.as(Exception?)
      stop = -> do
        abandoned.try { |error| raise error }
        checkpoint.call
      end
      storage = Support::FiberStorage.snapshot
      spawn do
        value = nil.as(ToolResult?)
        Support::FiberStorage.inherit(storage) do
          Support::Cancellation.nest(stop) { value = run.call }
        end
        finished.send(TimedResult.new(value, nil))
      rescue error : Exception
        finished.send(TimedResult.new(nil, error))
      end

      deadline = Time.instant + seconds.seconds
      expired = false
      loop do
        wait = {deadline - Time.instant, Support::Cancellation::CHECK_INTERVAL.seconds}.min
        select
        when timed = finished.receive
          return timed.error || timed.value
        when timeout({wait, Time::Span.zero}.max)
        end
        raise_if_outer_call_expired(around) { |error| abandoned = error }
        next if Time.instant < deadline
        return if expired

        expire.call
        expired = true
        deadline = Time.instant + TIMEOUT_GRACE
      end
    end

    # An expired call around this one stops the wait at once. A cancelled
    # chat does not: the tool stops at its own checkpoint, or finishes and
    # keeps its result, as it does without a timeout.
    private def raise_if_outer_call_expired(around : Proc(Nil)?, & : Exception ->) : Nil
      around.try(&.call)
    rescue error : Support::Cancellation::Expired
      yield error
      raise error
    rescue CancelledError
    end

    private def with_decline_notes(result : Tool::Content | Tool::Halt | Tool::BackgroundResult,
                                   input : Hash(String, JSON::Any)?) : Tool::Content | Tool::Halt | Tool::BackgroundResult
      notes = decline_notes(input)
      return result if notes.empty?

      result.is_a?(Tool::Halt) ? Tool::Halt.new(noted_content(result.content, notes)) : noted_content(result.as(Tool::Content), notes)
    end

    # What to tell the model about each question a person declined: the
    # notes kept with a task the call went on to, then those of *input*.
    # A program's own calls take theirs in the program.
    private def decline_notes(input : Hash(String, JSON::Any)?) : Array(String)
      return [] of String unless input

      notes = (input["notes"]?.try(&.as_a?) || [] of JSON::Any).map { |note| note_text(note) }
      (input["requests"]?.try(&.as_a?) || [] of JSON::Any).each do |request|
        next if request["call"]?

        note = Support::JSONValue.presence(Support::JSONValue.dig?(request, "response", "note"))
        notes << "The user declined: #{note_text(note)}" if note
      end
      notes
    end

    # The notes follow an MCP result as text blocks of its content.
    private def noted_content(result : Tool::Content, notes : Array(String)) : Tool::Content
      if result.is_a?(MCP::Result)
        data = result.to_h
        blocks = (data["content"]?.try(&.as_a?) || [] of JSON::Any).dup
        notes.each { |note| blocks << JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(note)}) }
        return MCP::Result.new(data.merge({"content" => JSON::Any.new(blocks)}), result.ui_uri)
      end

      content, attachments = split_tool_result(result)
      text = ([content] + notes).reject(&.empty?).join("\n\n")
      return text if attachments.empty?

      parts = [JSON::Any.new(text)] of Attachment | JSON::Any
      attachments.each { |attachment| parts << attachment }
      parts
    end

    # A tool that returns a Task pauses its call on it, or goes on in the
    # background.
    private def run_or_pause(tool : Tool, tool_call : ToolCall, task : Task,
                             input : Hash(String, JSON::Any)?) : Tool::BackgroundResult | Paused
      return run_in_background(tool_call, task) if input.nil? && !tool_call.is_a?(CodeExecution::ProgramCall) && background_call?(tool)

      pause_tool_call(tool_call, task.to_h, decline_notes(input))
    end

    private def pause_tool_call(tool_call : ToolCall, state : Hash(String, JSON::Any), notes : Array(String)) : Paused
      state = state.merge({"notes" => JSON::Any.new(notes.map { |note| JSON::Any.new(note) })}) unless notes.empty?
      record_tool_call_input(tool_call, state)
      PAUSED
    end

    private def paused?(tool_call : ToolCall) : Bool
      state = tool_call_input(tool_call)
      !state.nil? && (unanswered?(state) || state.has_key?("task"))
    end

    private def input_pending?(tool_call : ToolCall) : Bool
      unanswered?(tool_call_input(tool_call))
    end

    private def unanswered?(state : Hash(String, JSON::Any)?) : Bool
      requests = state.try(&.["requests"]?).try(&.as_a?) || [] of JSON::Any
      requests.any? { |request| request["response"]?.try(&.raw).nil? && !decided_in_program?(request.as_h) }
    end

    private def close_unstarted_tool_calls : Nil
      response = pending_tool_response
      return unless response

      pending_tool_calls(response).each do |tool_call|
        next if running_elsewhere?(tool_call)

        record_tool_call_input(tool_call, nil) if tool_call_input(tool_call)
        run_before_message
        run_after_message(add_message(unfinished_result(tool_call).mark_cancelled))
      end
    end

    private def tool_call_input(tool_call : ToolCall) : Hash(String, JSON::Any)?
      return tool_call.input if tool_call.is_a?(CodeExecution::ProgramCall)

      @tool_call_state.input(tool_call)
    end

    private def record_tool_call_input(tool_call : ToolCall, input : Hash(String, JSON::Any)?) : Nil
      if tool_call.is_a?(CodeExecution::ProgramCall)
        tool_call.input = input
        return
      end

      @tool_call_state.record_input(tool_call, input)
    end

    private def unanswered_questions(tool_call : ToolCall) : Array(Question)
      requests = tool_call_input(tool_call).try(&.["requests"]?).try(&.as_a?) || [] of JSON::Any
      requests.compact_map do |entry|
        data = entry.as_h
        Question.from_h(data, tool_call: tool_call, chat: self) if data["response"]?.try(&.raw).nil?
      end
    end

    private def pending_question(question : Question | ToolCall | String) : Question?
      id = case question
           in Question then question.id
           in ToolCall then question.id.to_s
           in String   then question
           end
      pending_questions.find { |pending| pending.id == id } ||
        (asked_question?(id) ? nil : raise(ArgumentError.new("Unknown question: #{id.inspect}")))
    end

    private def asked_question?(id : String) : Bool
      [id, id.rpartition('/').first].any? { |tool_call_id| !find_tool_call(tool_call_id).nil? }
    end

    private def record_answer(question : Question, response : Hash(String, JSON::Any)) : Bool
      tool_call = question.recorded_call
      return false unless tool_call

      recorded = false
      @tool_call_state.settle(tool_call) do |input|
        answered = question.answered_input(input, response)
        recorded = answered != input
        answered
      end
      recorded
    end

    # Records *response* to *question* and returns whether it did. An
    # approval is approved or denied only while no decision came first, so
    # of two people deciding at once, the first one's decision stands.
    private def settle_question(question : Question, response : Hash(String, JSON::Any)) : Bool
      return record_answer(question, response) if !question.approval? || question.nested?

      tool_call = question.tool_call
      return false unless tool_call

      @tool_call_state.exclusively do
        if approval_pending?(tool_call)
          response == Question::ACCEPTED ? approve(question) : refuse(tool_call, response["note"]?)
          true
        else
          false
        end
      end
    end

    private def refuse(tool_call : ToolCall, note : JSON::Any?) : Nil
      record_tool_call_decision(tool_call, false)
      @tool_call_state.record_decline_note(tool_call, note) if note
    end

    private def decline_note(tool_call : ToolCall) : JSON::Any?
      @tool_call_state.decline_note(tool_call)
    end

    private def note_text(note : JSON::Any) : String
      note.as_s? || note.to_json
    end

    private def tool_choice : String?
      @tool_prefs["choice"]?.try(&.as_s?)
    end

    private def clear_tool_choice : Nil
      @tool_prefs["choice"] = JSON::Any.new(nil)
    end

    private def apply_tool_choice(choice : Nil) : Nil
      clear_tool_choice
    end

    # A chat with MCP servers checks its choice once it lists their tools
    # (`check_requested_tool_choice`), so building it never contacts them.
    private def apply_tool_choice(choice : String | Symbol | Tool | Tool.class) : Nil
      normalized = normalize_tool_choice(choice)
      check_tool_choice(normalized, choice.is_a?(Tool) ? normalized : choice.to_s) if mcp.empty?
      @tool_prefs["choice"] = JSON::Any.new(normalized)
    end

    private def check_tool_choice(choice : String?, given : String? = choice) : Nil
      return if choice.nil? || TOOL_CHOICE_MODES.includes?(choice) || tools.has_key?(choice)

      invalid_tool_choice("Invalid tool choice: #{given}. Valid choices are: " \
                          "#{(TOOL_CHOICE_MODES + tools.keys).join(", ")}")
    end

    # A forced call with no tools to call would reach the provider without
    # the constraint, since protocols drop a choice when there are no tools.
    # A chat without MCP servers has checked its choice already.
    private def check_requested_tool_choice : Nil
      return if mcp.empty?

      check_tool_choice(tool_choice)
      if tool_choice == "required" && tools.empty?
        invalid_tool_choice("Tool choice required needs a tool, and the chat has none")
      end
    end

    private def invalid_tool_choice(message : String) : NoReturn
      unreachable = mcp.unreachable
      message += ". These MCP servers can't be reached right now: #{unreachable.join(", ")}" unless unreachable.empty?
      raise InvalidToolChoiceError.new(message)
    end

    private def hidden_from_model?(tool : Tool) : Bool
      tool.is_a?(MCP::Tool) && !tool.visibility.includes?("model")
    end

    # Refuses attachments an MCP::Prompt has no place for. Called by
    # `ask_later` here and by a persistence integration. Only an empty
    # String or collection counts as none (ruby_llm: whatever answers
    # `empty?`, which a Crystal Path or IO does not, or not publicly).
    #
    # :nodoc:
    def raise_if_prompt_attachments!(message, attachments) : Nil
      return unless message.is_a?(MCP::Prompt) && attachments
      return if (attachments.is_a?(String) || attachments.is_a?(Enumerable) || attachments.is_a?(NamedTuple)) &&
                attachments.empty?

      raise ArgumentError.new("An MCP::Prompt carries its own messages, so it takes no attachments")
    end

    private def with_mcp_outages(list : Array(Message)) : Array(Message)
      unreachable = mcp.unreachable
      return list if unreachable.empty?

      note = "These MCP servers can't be reached right now, so their tools are unavailable: " \
             "#{unreachable.join(", ")}. If a request needs them, say so."
      index = list.index { |message| message.role != "system" } || list.size
      list.dup.insert(index, Message.new(role: :system, content: note))
    end

    private def task_for(tool_call : ToolCall, state : Hash(String, JSON::Any)) : Task
      if tool = tool_for(tool_call)
        return tool.task(state, tool_call: tool_call)
      end
      return MCP::Task.load(nil, state, tool_call: tool_call) if state["task"]?.try(&.as_h?).try(&.has_key?("taskId"))

      Task.load(state, tool_call: tool_call)
    end

    private def cancel_tasks : Nil
      response = pending_tool_response
      return unless response

      pending_tool_calls(response).each do |tool_call|
        state = tool_call_input(tool_call)
        next unless state && state.has_key?("task")

        cancel_task(tool_call, state)
        record_tool_call_input(tool_call, nil)
      end
    end

    private def cancel_task(tool_call : ToolCall, state : Hash(String, JSON::Any)) : Nil
      task_for(tool_call, state).cancel
    rescue error : Error | ConfigurationError
      CrystalLLM.logger.debug { "CrystalLLM could not cancel the task of tool call #{tool_call.id}: #{error.message}" }
    rescue error : Exception
      CrystalLLM.logger.warn do
        "CrystalLLM could not cancel the task of tool call #{tool_call.id}: #{error.class}: #{error.message}"
      end
    end

    private def pending_task_states : Array({ToolCall, Hash(String, JSON::Any)})
      states = [] of {ToolCall, Hash(String, JSON::Any)}
      response = pending_tool_response
      return states unless response

      pending_tool_calls(response).each do |tool_call|
        state = tool_call_input(tool_call)
        states << {tool_call, state} if state && state.has_key?("task") && !unanswered?(state)
      end
      states
    end

    # Whether a task waits to be resumed. Reads each first, so one that can't
    # be loaded raises before anything runs, unless the chat is stopping.
    private def resumable_tasks? : Bool
      states = pending_task_states
      states.each { |tool_call, state| check_task(tool_call, state) }
      !states.empty?
    end

    private def check_task(tool_call : ToolCall, state : Hash(String, JSON::Any)) : Nil
      task_for(tool_call, state)
      nil
    rescue error : Exception
      raise error unless cancellation_requested?
    end

    private def cancellation_requested? : Bool
      raise_if_cancelled!
      false
    rescue error : Exception
      error.is_a?(CancelledError)
    end

    private def apply_tool_concurrency(value : Bool | String | Symbol | Nil) : Nil
      @concurrency_chosen = !value.nil?
      @concurrency = normalize_tool_concurrency(value.nil? ? @config.tool_concurrency : value)
    end

    # Divergence: Crystal's concurrency is fibers, so true is "fibers"
    # (ruby_llm's is `:threads`), "threads" is an unknown mode, and a blank
    # String, which a configuration file may hold, counts as off.
    private def normalize_tool_concurrency(concurrency : Bool | String | Symbol | Nil) : String?
      return nil if concurrency.nil? || concurrency == false
      return "fibers" if concurrency == true

      normalized = concurrency.to_s
      return nil if normalized.strip.empty?
      return normalized if ToolConcurrency::MODES.includes?(normalized)

      raise ArgumentError.new("Unknown tool concurrency: #{concurrency.inspect}. " \
                              "Available modes: #{ToolConcurrency::MODES.join(", ")}")
    end

    private def apply_tool_calls(value : String | Symbol | Int | Nil) : Nil
      cap = value.is_a?(Int) && value > 1 ? value.to_i32 : nil
      calls = value.nil? || cap ? nil : normalize_calls(value)
      @tool_call_cap = cap
      @tool_prefs["calls"] = JSON::Any.new(calls)
    end

    private def normalize_calls(calls : String | Symbol | Int) : String
      case calls
      when "many", :many  then "many"
      when "one", :one, 1 then "one"
      else
        raise ArgumentError.new(
          "Invalid calls value: #{calls.inspect}. Valid values are: :many, :one, or a positive integer")
      end
    end

    private def normalize_limit(option : String, limit : Int?) : Int32?
      return nil if limit.nil?
      return limit.to_i32 if limit > 0

      raise ArgumentError.new("Invalid #{option} value: #{limit.inspect}. Valid values are positive integers")
    end

    private def normalize_cost_limit(limit : Number?) : Int32 | Float64 | Nil
      return if limit.nil?
      return Tool.seconds(limit) if limit > 0 && limit.to_f64.finite?

      raise ArgumentError.new("Invalid cost value: #{limit.inspect}. Valid values are positive amounts in US dollars")
    end

    private def normalize_tool_timeout(seconds : Number?) : Int32 | Float64 | Nil
      return if seconds.nil?
      return Tool.seconds(seconds) if Tool.timeout?(seconds)

      raise ArgumentError.new("Invalid timeout value: #{seconds.inspect}. Valid values are positive numbers of seconds")
    end

    private def normalize_tool_choice(choice : String | Symbol) : String
      choice.to_s
    end

    private def normalize_tool_choice(choice : Tool) : String
      choice.qualified_name
    end

    private def normalize_tool_choice(choice : Tool.class) : String
      matched = @tools.find { |_name, tool| tool.class <= choice }
      return matched[0] if matched

      [choice.namespace, choice.tool_name].compact.join("_")
    end

    private def forced_tool_choice? : Bool
      choice = tool_choice
      !choice.nil? && choice != "auto" && choice != "none"
    end

    private def last_non_system_message : Message?
      messages.reverse_each.find { |message| message.role != "system" && !Compaction.summary?(message) }
    end

    private def pending_tool_response : Message?
      response = latest_response(messages)
      response if response && response.tool_call? && !pending_tool_calls(response).empty?
    end

    # A blank response answers nothing, so it never hides the round before
    # it, as the placeholder of a process that died after a tool finished.
    private def latest_response(list : Array(Message)) : Message?
      list.reverse_each.find do |message|
        message.role != "system" && !message.tool_result? && !blank_response?(message) &&
          !Compaction.summary?(message)
      end
    end

    # What a process leaves behind before the provider answers, unlike a
    # blank answer, which carries its finish reason or usage. Public for a
    # persistence layer (upstream calls it with `send`).
    #
    # :nodoc:
    def placeholder?(message : Message?) : Bool
      return false unless message && Chat.placeholder_shape?(message.role, message.finish_reason)
      return false unless blank_response?(message) && !unfinished?(message)

      message.tokens.input.nil?
    end

    private def blank_response?(message : Message) : Bool
      message.role == "assistant" && !message.tool_call? && message.content.to_s.strip.empty? &&
        message.attachments.empty? && message.thinking.nil? && message.server_tool_calls.empty? &&
        no_raw_output?(message)
    end

    # A compaction marker alone is the row made for a summary not yet
    # stored, so it carries no output.
    private def no_raw_output?(message : Message) : Bool
      (message.raw_content.nil? || Message.compaction_placeholder?(message.raw_content)) &&
        message.raw_reasoning.nil?
    end

    private def pending_tool_calls(response : Message) : ToolCall::Collection
      answered = messages.compact_map { |message| message.tool_call_id if message.tool_result? }
      ToolCall::Collection.new(response.tool_calls.to_h.reject { |_, call| answered.includes?(call.id) })
    end

    # :nodoc:
    def inspect_attributes
      {
        model:             model.id,
        provider:          provider.slug,
        messages:          messages.size,
        tools:             tools.keys,
        awaiting_approval: awaiting_approval_names,
      }
    end

    private def awaiting_approval_names : Array(String)
      pending_questions.select(&.approval?).compact_map(&.tool_call.try(&.name)).uniq
    end
  end

  # A subclass nothing uses. A union names a class differently once the
  # class has a subclass, so when an application's (or a spec's) subclass
  # was the first, `Instrumentation::Payload` could already be resolved, and
  # Crystal 1.21 then rejected the program ("instance variable '@entries' of
  # Hash(...) must be ..."). With one declared here, the union never changes.
  private class SubclassedChat < Chat
  end
end
