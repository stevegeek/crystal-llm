# ported from lib/ruby_llm/batch.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A Batch is a provider-side batch of requests: chats awaiting a
  # response (or texts awaiting embeddings) go in together, answers come
  # back at batch prices, typically within hours. Persist the id, pick the
  # batch back up from any process, and collect the results once
  # processing ends.
  #
  #     chats = documents.map do |doc|
  #       CrystalLLM.chat(model: "claude-haiku-4-5").ask_later(doc.text)
  #     end
  #     batch = CrystalLLM.batch(chats)
  #     batch.id                # => "msgbatch_01EhcDuvb5XfWqcdJArbsfNX"
  #     batch.refresh.complete? # => false, check back later
  #     batch.messages          # the responses, in submission order
  #
  # Divergences from ruby_llm, where a provider and a Batch exchange plain
  # Hashes and Arrays:
  # - A request of a batch (`Provider#create_batch`) is a
  #   `Hash(String, JSON::Any)` with the keys "custom_id", "model",
  #   "payload", and "headers" (a chat) or "text" (an embedding).
  # - The description of a batch (`create_batch`, `find_batch`,
  #   `cancel_batch`) is a `Hash(String, JSON::Any)` with the keys "id",
  #   "raw_status", "completed", and optionally "request_counts",
  #   "request_count", "reported_cost" (the Hash `Cost#to_h` returns), and
  #   "batch_protocol" (the registered name of the protocol that made it).
  #   `Batch.new(description, provider: ...)` reads one.
  # - One collected answer (`Provider#batch_results`) is a `Batch::Result`,
  #   ruby_llm's `[index, result, failure_status, billed]` Array, and
  #   `billed` a `Batch::Billed`, its `{tokens:, model:, operation:,
  #   category:}` Hash.
  # - The persistence adapter is a `Batch::Store`, a record that stands for
  #   a chat includes `Batch::ChatRecord`, and a store's delivery hook is a
  #   `Batch::Delivery` Proc.
  # - Statuses are Strings.
  class Batch
    include Support::Inspectable

    # :nodoc:
    AWAITING_ROLES = %w[user tool]

    # The usage a request that failed was still billed.
    record Billed, tokens : Tokens, model : String?, operation : String = "chat", category : String = "text_tokens"

    # One answered request of a batch: the *index* it was submitted at, the
    # Message or Embedding (nil when the request failed), "failed" or
    # "cancelled" for a request without one, and what a failed request was
    # still billed.
    record Result, index : Int32, result : Message | Embedding | Nil = nil, failure_status : String? = nil,
      billed : Billed? = nil

    # What a request of a batch is answered with.
    alias Answer = Message | Embedding | Nil

    # A record of a persistence integration that stands for a chat, as
    # ruby_llm's records answering `to_llm` do.
    module ChatRecord
      abstract def to_llm : Chat
    end

    # What `submit` takes.
    alias Record = Chat | EmbeddingRequest | ChatRecord

    # Runs a delivery in a store's own turn: it is given the index of the
    # request, whether the delivery is that of a failed request's usage,
    # and the delivery itself, and returns false when it could not run it.
    alias Delivery = Proc(Int32, Bool, Proc(Nil), Bool)

    # The persistence adapter for batches (`Configuration#batch_store`),
    # installed by a persistence integration.
    abstract class Store
      # Returns the persisted batch with the provider's *id*, or nil.
      abstract def fetch(id : String, *, provider : String | Symbol | Nil, context : Context?) : Batch?

      # Persists a batch just submitted, with the records it was built from.
      abstract def persist(batch : Batch, records : Array(Chat | ChatRecord)) : Nil

      # Persists the state of *batch* after a refresh or a cancellation.
      abstract def sync(batch : Batch) : Nil
    end

    # The provider's batch id. Persist it to load the batch again later
    # from any process with `.find`.
    getter id : String

    # The provider-neutral lifecycle status: "pending", "succeeded",
    # "failed", or "cancelled". Refreshed by `#refresh`.
    getter status : String

    # The provider-reported status string, such as "in_progress".
    # Refreshed by `#refresh`.
    getter raw_status : String?

    # The provider-reported request tallies by state, or nil when the
    # provider does not report them.
    getter request_counts : Hash(String, JSON::Any)?

    # The submitted Chat objects in order, or nil when the batch was
    # loaded by id via `.find` or holds embedding requests. A batch a
    # store loaded holds nil for a chat that no longer exists.
    getter chats : Array(Chat?)?

    # The submitted EmbeddingRequest objects in order, or nil when the
    # batch was loaded by id via `.find` or holds chats.
    getter requests : Array(EmbeddingRequest)?

    # The normalized outcome of each collected request, in submission order.
    # Values are "succeeded", "failed", or "cancelled".
    getter statuses : Array(String?)

    # :nodoc:
    getter batch_protocol : String?

    # :nodoc:
    getter reported_cost : Cost?

    @provider : Provider
    @store : Store?
    @delivered : Hash(Int32, Bool)
    @delivery : Delivery?
    @completed : Bool
    @request_count : Int32?
    @messages : Array(Answer)? = nil
    @deferred = false
    @handing_off = false
    @reported = Set(Int32).new
    @recorded = Set(Int32).new

    # Submits chats or embedding requests to their shared provider as a
    # batch and returns a new Batch. Accepts a single Chat or an array.
    # Every chat must be awaiting the model (see `Chat#ask_later`), and all
    # requests must use the same provider.
    #
    #     chats = tickets.map do |ticket|
    #       CrystalLLM.chat(model: "claude-haiku-4-5").ask_later(ticket.body)
    #     end
    #     batch = CrystalLLM::Batch.submit(chats)
    #     batch.status     # => "pending"
    #     batch.raw_status # => "in_progress"
    #
    # Raises ArgumentError if the batch is empty, mixes providers, mixes
    # chats with embedding requests, or includes a chat that is not
    # awaiting the model.
    def self.submit(chats) : Batch
      records = wrap_records(chats)
      return submit_embeddings(records) if records.any?(EmbeddingRequest)

      submit_chats(records)
    end

    # Returns a Batch reflecting the provider's current state for *id*.
    # Use it to pick a batch back up from any process.
    #
    #     batch = CrystalLLM::Batch.find("msgbatch_01EhcDuvb5XfWqcdJArbsfNX",
    #       provider: :anthropic)
    #     batch.complete? # => true
    #
    # Pass *context* to use a Context in place of the global
    # configuration. Raises ArgumentError if *provider* is not given.
    def self.find(id : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil) : Batch
      config = context.try(&.config) || CrystalLLM.config
      persisted = config.batch_store.try(&.fetch(id, provider: provider, context: context))
      return persisted if persisted

      unless provider
        raise ArgumentError.new("Provider must be specified to find a batch that is not persisted by CrystalLLM")
      end

      provider_instance = Provider.resolve!(provider).new(config)
      unless provider_instance.batches?
        raise Error.new("#{provider_instance.slug} doesn't support batch requests")
      end

      new(provider_instance.find_batch(id), provider: provider_instance, store: config.batch_store)
    end

    # :nodoc:
    def self.awaiting_response?(chat : Chat) : Bool
      last = chat.messages.reverse.find { |message| message.role != "system" }
      !last.nil? && AWAITING_ROLES.includes?(last.role)
    end

    private def self.submit_chats(records : Array(Record)) : Batch
      chats = normalize_chats(records)

      provider = shared_provider(chats)
      CrystalLLM.instrument("batch.crystal_llm", config: provider.config, provider: provider.slug,
        provider_class: provider.name, requests: chats.size) do |event|
        requests = chats.map_with_index do |chat, index|
          Support::JSONValue.object(custom_id: index.to_s, model: chat.model.id, payload: chat.render,
            headers: chat.headers)
        end
        store = provider.config.batch_store
        batch = new(provider.create_batch(requests), provider: provider, chats: chats, store: store)
        if store
          given = [] of Chat | ChatRecord
          records.each { |record| given << record unless record.is_a?(EmbeddingRequest) }
          store.persist(batch, given)
        end
        event["batch_id"] = batch.id
        batch
      end
    end

    private def self.submit_embeddings(records : Array(Record)) : Batch
      requests = records.compact_map(&.as?(EmbeddingRequest))
      unless requests.size == records.size
        raise ArgumentError.new("A batch takes chats or embedding requests, not both")
      end

      provider = shared_provider(requests)
      CrystalLLM.instrument("batch.crystal_llm", config: provider.config, provider: provider.slug,
        provider_class: provider.name, requests: requests.size) do |event|
        lines = requests.map_with_index do |request, index|
          Support::JSONValue.object(custom_id: index.to_s, model: request.model.id, payload: request.render,
            text: request.text)
        end
        batch = new(provider.create_batch(lines), provider: provider, requests: requests,
          store: provider.config.batch_store)
        event["batch_id"] = batch.id
        batch
      end
    end

    private def self.wrap_records(records : Record) : Array(Record)
      [records] of Record
    end

    private def self.wrap_records(records : Nil) : Array(Record)
      [] of Record
    end

    private def self.wrap_records(records : Enumerable) : Array(Record)
      records.map(&.as(Record)).to_a
    end

    private def self.normalize_chats(records : Array(Record)) : Array(Chat)
      normalized = records.map do |record|
        case record
        in Chat             then record
        in ChatRecord       then record.to_llm
        in EmbeddingRequest then raise ArgumentError.new("A batch takes chats or embedding requests, not both")
        end
      end
      raise ArgumentError.new("Cannot submit an empty batch") if normalized.empty?

      unless normalized.all? { |chat| awaiting_model?(chat) }
        raise ArgumentError.new(
          "Every chat in a batch must be awaiting the model; stage one with ask_later, or run_tools first"
        )
      end

      reject_code_tools(normalized)
    end

    private def self.reject_code_tools(chats : Array(Chat)) : Array(Chat)
      return chats if chats.none? { |chat| code_tools?(chat) || chat.program_waiting? }

      raise ArgumentError.new("A batch cannot return each result to code that calls a chat's tools while it waits")
    end

    private def self.code_tools?(chat : Chat) : Bool
      options = chat.code_execution.as?(CodeExecution::Options)
      return false unless options.responds_to?(:native?) && options.responds_to?(:tools) && options.native?

      tools = options.tools
      tools.is_a?(Array) ? !tools.empty? : tools == true
    end

    private def self.awaiting_model?(chat : Chat) : Bool
      !chat.complete? && awaiting_response?(chat)
    end

    private def self.shared_provider(chats : Array(Chat) | Array(EmbeddingRequest)) : Provider
      slugs = chats.map(&.provider.slug).uniq
      if slugs.size > 1
        raise ArgumentError.new("A batch takes one provider per submission, got: #{slugs.join(", ")}")
      end

      provider = chats.first.provider
      unless chats.all?(&.provider.same_credentials?(provider))
        raise ArgumentError.new("A batch takes one set of credentials per submission")
      end

      raise Error.new("#{provider.slug} doesn't support batch requests") unless provider.batches?

      provider
    end

    # Builds a batch from the description *state* a provider returned.
    #
    # :nodoc:
    def initialize(state : Hash(String, JSON::Any), *, @provider : Provider,
                   chats : Array(Chat) | Array(Chat?) | Nil = nil, @requests : Array(EmbeddingRequest)? = nil,
                   batch_protocol : Protocol.class | String | Symbol | Nil = nil, @store : Store? = nil,
                   delivered : Enumerable(Int32) = [] of Int32, @delivery : Delivery? = nil)
      @chats = chats.try(&.map(&.as(Chat?)))
      @batch_protocol = protocol_name(batch_protocol)
      @delivered = delivered.to_h { |index| {index, true} }
      @statuses = [] of String?
      @id = ""
      @status = "pending"
      @completed = false
      apply(state)
    end

    # :nodoc:
    def self.new(*, provider : Provider, id : String, raw_status : String?, completed : Bool,
                 chats : Array(Chat) | Array(Chat?) | Nil = nil, requests : Array(EmbeddingRequest)? = nil,
                 batch_protocol : Protocol.class | String | Symbol | Nil = nil, store : Store? = nil,
                 delivered : Enumerable(Int32) = [] of Int32, delivery : Delivery? = nil, request_counts = nil,
                 request_count : Int? = nil, reported_cost : Cost? = nil) : Batch
      state = Support::JSONValue.object(id: id, raw_status: raw_status, completed: completed,
        request_counts: request_counts, request_count: request_count.try(&.to_i64),
        reported_cost: reported_cost.try(&.to_h))
      new(state, provider: provider, chats: chats, requests: requests, batch_protocol: batch_protocol,
        store: store, delivered: delivered, delivery: delivery)
    end

    # The slug of the provider running the batch, as a String.
    def provider : String
      @provider.slug
    end

    # Returns whether the batch has finished processing, as of the last
    # state fetched from the provider. Never contacts the provider; poll
    # with `#refresh`.
    #
    #     sleep 60.seconds until batch.refresh.complete?
    def complete? : Bool
      @completed
    end

    # Returns whether the provider completed the batch successfully.
    def succeeded? : Bool
      status == "succeeded"
    end

    # Returns whether the provider failed or expired the batch.
    def failed? : Bool
      status == "failed"
    end

    # Returns whether the provider cancelled the batch.
    def cancelled? : Bool
      status == "cancelled"
    end

    # Re-fetches the batch from the provider, updating `#status`,
    # `#raw_status`, `#request_counts`, and `#complete?`. Returns self.
    def refresh : self
      apply(@provider.find_batch(id))
      persist_state
      self
    end

    # Asks the provider to cancel the batch and applies the new state.
    # Requests already processed still return results. Returns self.
    def cancel : self
      apply(@provider.cancel_batch(id))
      persist_state
      self
    end

    # Returns the answers in submission order, nil where a request
    # failed. In a chat batch the answers are Messages, each also appended
    # to its chat; in an embeddings batch they are Embeddings, each also
    # hydrated into its request's `EmbeddingRequest#result`. Fetches
    # results from the provider; cached once `#complete?` is true, so
    # collecting early keeps reading fresh.
    #
    #     batch.messages.each do |message|
    #       puts message.try(&.content)
    #     end
    #
    # Raises Error when the provider returns malformed result indices.
    def messages : Array(Answer)
      if messages = @messages
        return messages
      end

      @deferred = false
      collected = collect_results
      @messages = collected if @completed && !@deferred
      collected
    end

    # :ditto:
    def results : Array(Answer)
      messages
    end

    # Returns token usage aggregated across the batch's collected responses.
    def tokens : Tokens
      Tokens.aggregate(messages.compact.map(&.tokens.as(Tokens?)))
    end

    # Returns a Cost for the batch. Uses the provider's reported total when
    # available, otherwise aggregates collected response costs at batch
    # rates. The total is nil until the batch ends or when pricing is
    # unknown.
    def cost : Cost
      if reported_cost = self.reported_cost
        return Cost.aggregate([reported_cost] of Cost?, complete: complete?)
      end
      return Cost.aggregate([] of Cost?, complete: false) unless complete?

      Cost.aggregate(messages.compact.map(&.cost.as(Cost?)))
    end

    private def persist_state : Nil
      @store.try(&.sync(self))
    end

    private def apply(attributes : Hash(String, JSON::Any)) : Nil
      if name = Support::JSONValue.string?(attributes["batch_protocol"]?)
        @batch_protocol = name
      end
      @id = Support::JSONValue.string?(attributes.fetch("id") { raise KeyError.new(%(Missing hash key: "id")) }) || ""
      @raw_status = Support::JSONValue.string?(
        attributes.fetch("raw_status") { raise KeyError.new(%(Missing hash key: "raw_status")) })
      @completed = Support::JSONValue.truthy?(
        attributes.fetch("completed") { raise KeyError.new(%(Missing hash key: "completed")) })
      @request_counts = attributes["request_counts"]?.try(&.as_h?)
      @request_count = Support::JSONValue.integer?(attributes["request_count"]?).try(&.to_i32)
      if cost = attributes["reported_cost"]?.try(&.as_h?)
        @reported_cost = Cost.from_h(cost)
      end
      @status = @provider.batch_status(@raw_status, completed: @completed, batch_protocol: @batch_protocol)
    end

    private def protocol_name(protocol : Protocol.class | String | Symbol | Nil) : String?
      case protocol
      in Nil            then nil
      in String, Symbol then protocol.to_s
      in Protocol.class then @provider.batch_protocol_name(protocol)
      end
    end

    private def collect_results : Array(Answer)
      results = @provider.batch_results(id, batch_protocol: @batch_protocol)
      validate_result_indices(results)
      slots = Array(Answer).new(result_slot_count(results), nil)

      results.each do |entry|
        index = entry.index
        entry = validate_embedding_result(entry)
        result = entry.result
        if result.is_a?(Message)
          result = Chat::ToolCallIds.new(namespace: [@provider.slug, id, index]).assign(result)
        end
        slots[index] = result
        deliver(index, result, entry.failure_status)
        if billed = entry.billed
          deliver_failed_usage(index, billed)
        end
      end

      fill_missing_statuses(slots.size) if complete?

      slots
    end

    private def validate_result_indices(results : Array(Result)) : Nil
      count = known_request_count
      indices = results.map(&.index)
      invalid = indices.find { |index| index < 0 || (count && index >= count) }
      raise Error.new("Invalid batch result index: #{invalid}") if invalid

      duplicate = indices.tally.find { |_, occurrences| occurrences > 1 }
      raise Error.new("Duplicate batch result index: #{duplicate[0]}") if duplicate
    end

    private def known_request_count : Int32?
      chats.try(&.size) || requests.try(&.size) || @request_count
    end

    private def result_slot_count(results : Array(Result)) : Int32
      known_request_count || ((results.max_of?(&.index) || -1) + 1)
    end

    private def fill_missing_statuses(size : Int32) : Nil
      missing_status = cancelled? ? "cancelled" : "failed"
      size.times { |index| record_status(index, statuses[index]? || missing_status) }
    end

    private def record_status(index : Int32, status : String?) : Nil
      (index + 1 - statuses.size).times { statuses << nil }
      statuses[index] = status
    end

    # Collecting early keeps reading fresh, so a result already delivered
    # comes back on every later poll: hand each one over once. A result with
    # no chat or request waits for completion, because a poller that finds
    # the batch by id gets a new object each time.
    private def deliver(index : Int32, result : Answer, failure_status : String?) : Nil
      record_status(index, result ? "succeeded" : failure_status)
      case result
      in Nil
      in Embedding then deliver_embedding(index, result)
      in Message   then deliver_message(index, result)
      end
    end

    private def deliver_embedding(index : Int32, embedding : Embedding) : Nil
      request = requests.try(&.[index]?)
      entry = attach_batch_usage(embedding, operation: "embedding", model: request.try(&.model),
        category: "embeddings")
      return if settled?(index, !request.nil?)

      @delivered[index] = true
      report_batch_usage(entry) if entry
      request.try(&.result=(embedding))
    end

    private def deliver_message(index : Int32, message : Message) : Nil
      chat = chats.try(&.[index]?)
      entry = attach_batch_usage(message, operation: "chat", model: chat.try(&.model), category: "text_tokens",
        owner: chat.try(&.owner))
      return if settled?(index, !chat.nil?) || (chat && already_in_chat?(chat, message))

      delivered = hand_off_message(index, chat, message, entry)
      delivered ? (@delivered[index] = true) : (@deferred = true)
    end

    private def hand_off_message(index : Int32, chat : Chat?, message : Message,
                                 entry : Accounting::Usage::Entry?) : Bool
      appended = false
      exclusively(index) do
        @delivered[index] = true
        report_batch_usage(entry, chat: chat) if entry && !@reported.includes?(index)
        @reported << index if chat
        record_usage = !@recorded.includes?(index)
        @recorded << index if chat
        chat.try(&.add_completion(message, record_usage: record_usage) { appended = true })
        nil
      end
    rescue error
      release(index, appended: appended == true)
      raise error
    end

    # A callback can collect this very batch before it raises, and a
    # rolled-back delivery takes its usage with it.
    private def release(index : Int32, *, appended : Bool) : Nil
      @messages = nil
      @delivered.delete(index) if @delivery || !appended
      @recorded.delete(index) if @delivery
    end

    # A slot CrystalLLM could not parse still cost what the provider
    # reported.
    private def deliver_failed_usage(index : Int32, billed : Billed) : Nil
      chat = chats.try(&.[index]?)
      owner = chat || requests.try(&.[index]?)
      entry = failed_usage_entry(billed, chat, model: owner.try(&.model))
      return if entry.nil? || settled?(index, !owner.nil?)

      delivered = exclusively(index, failed: true) do
        report_batch_usage(entry, chat: chat)
        chat.try(&.add_usage_entry(entry))
        nil
      end
      delivered ? (@delivered[index] = true) : (@deferred = true)
    end

    private def validate_embedding_result(entry : Result) : Result
      embedding = entry.result
      request = requests.try(&.[entry.index]?)
      return entry unless embedding.is_a?(Embedding) && request
      return entry if matching_embedding_count?(embedding.raw_vectors, request.text)

      CrystalLLM.logger.warn { "Batch request #{entry.index} failed: embedding count did not match staged input" }
      Result.new(index: entry.index, failure_status: "failed", billed: failed_embedding_usage(embedding))
    end

    private def matching_embedding_count?(vectors : Embedding::RawVector | Array(Embedding::RawVector),
                                          text : String | Array(String)) : Bool
      return numbers?(vectors) unless text.is_a?(Array)

      vectors.is_a?(Array(Embedding::RawVector)) && vectors.size == text.size && vectors.all? { |vector| numbers?(vector) }
    end

    private def numbers?(vector : Embedding::RawVector | Array(Embedding::RawVector)) : Bool
      (vector.is_a?(Array(Float64)) || vector.is_a?(Array(Int64))) && !vector.empty?
    end

    private def failed_embedding_usage(embedding : Embedding) : Billed?
      tokens = embedding.tokens
      return if tokens.to_h.empty?

      Billed.new(tokens: tokens, model: embedding.model, operation: "embedding", category: "embeddings")
    end

    private def settled?(index : Int32, owned : Bool) : Bool
      @delivered[index]? == true || !(owned || complete?)
    end

    # A store may run this in its own turn, returning false when it could
    # not, so the next poll delivers the result. A callback that polls the
    # batch during a handoff delivers nothing: a failed handoff can undo
    # only its own slot.
    private def exclusively(index : Int32, *, failed : Bool = false, &deliver : -> Nil) : Bool
      return false if @handing_off

      begin
        @handing_off = true
        if delivery = @delivery
          return delivery.call(index, failed, deliver)
        end

        deliver.call
        true
      ensure
        @handing_off = false
      end
    end

    private def attach_batch_usage(result : Message | Embedding, *, operation : String, model : Model?,
                                   category : String,
                                   owner : Accounting::Usage::Owner? = nil) : Accounting::Usage::Entry?
      return unless result.crystal_llm_usage_entries.empty?

      model ||= result.model.try { |id| result_model(id) }
      entry = batch_usage_entry(
        operation: operation, model_id: result.model || model.try(&.id), model: model, status: "succeeded",
        tokens: result.tokens, category: category, message: result.as?(Message), owner: owner
      )
      result.crystal_llm_usage_entries = [entry]
      entry
    end

    private def failed_usage_entry(billed : Billed, chat : Chat?, *, model : Model?) : Accounting::Usage::Entry?
      model_id = billed.model
      model ||= model_id.try { |id| result_model(id) }
      model_id ||= model.try(&.id)
      return unless model_id

      batch_usage_entry(operation: billed.operation, model_id: model_id, model: model, status: "failed",
        tokens: billed.tokens, category: billed.category, owner: chat.try(&.owner))
    end

    private def batch_usage_entry(*, operation : String, model_id : String?, model : Model?, status : String,
                                  tokens : Tokens, category : String, message : Message? = nil,
                                  owner : Accounting::Usage::Owner? = nil) : Accounting::Usage::Entry
      Accounting::Usage::Entry.new(
        operation: operation,
        provider: @provider.slug,
        model: model_id,
        status: status,
        tokens: tokens,
        cost: @provider.batch_cost(tokens, model: model, category: category),
        message: message,
        owner: owner || Accounting::Usage.owner,
        workflow: Accounting::Usage.workflow
      )
    end

    # A chat writes its own ledger row when it takes the answer. Anything
    # else, such as a batch picked up by id, gets a row with no chat.
    private def report_batch_usage(entry : Accounting::Usage::Entry, *, chat : Chat? = nil) : Nil
      if chat
        Accounting::Usage.instrument(entry, config: @provider.config)
      else
        Accounting::Usage.report(entry, config: @provider.config)
      end
    end

    private def result_model(model_id : String) : Model?
      CrystalLLM.models.find(model_id, provider: @provider.slug, config: @provider.config)
    rescue ModelNotFoundError
      nil
    end

    # A plain answer is the chat's last non-system message once it arrives.
    # A tool-call answer is not: running its tools adds messages after it,
    # so we match on its tool-call ids instead.
    private def already_in_chat?(chat : Chat, message : Message) : Bool
      return !Batch.awaiting_response?(chat) unless message.tool_call?

      tool_calls_delivered?(chat, message)
    end

    private def tool_calls_delivered?(chat : Chat, message : Message) : Bool
      calls = chat.messages.flat_map(&.tool_calls.to_a)
      legacy_ids = calls.select { |call| call.provider_call_id == call.id }.map(&.id)
      keys = message.tool_calls.keys
      provider_ids = message.tool_calls.map(&.provider_call_id)
      calls.any? { |call| keys.includes?(call.id) } || legacy_ids.any? { |id| provider_ids.includes?(id) }
    end

    # What the batch modules of the protocols share. Mixed into a Protocol.
    #
    # Divergence from ruby_llm: a result is a `Batch::Result`, and the usage
    # of an answer that could not be read comes from
    # `batch_completion_usage`, which calls the protocol's own
    # `parse_completion_usage` (ruby_llm sends the private message to the
    # parser).
    #
    # :nodoc:
    module Helpers
      # The usage the completion *body* reports, as the keywords of
      # `Message.new`.
      def batch_completion_usage(body : JSON::Any)
        {% begin %}
          {% method = nil %}
          {% for type in [@type] + @type.ancestors %}
            {% method = method || type.methods.find { |candidate| candidate.name == "parse_completion_usage" } %}
          {% end %}
          {% if method && method.args[0].restriction.stringify.includes?("Hash") %}
            parse_completion_usage(body.as_h)
          {% else %}
            parse_completion_usage(body)
          {% end %}
        {% end %}
      end

      private def batch_result_index(id : String?) : Int32
        raise ArgumentError.new("Invalid batch result id: #{id.inspect}") if id.nil?

        id.to_i
      end

      private def batch_failure(custom_id : String?, detail : String?, *, status : String | Symbol = "failed") : String
        CrystalLLM.logger.warn { ["Batch request #{custom_id} #{status}", detail].compact.join(": ") }
        status.to_s.matches?(/cancel/i) ? "cancelled" : "failed"
      end

      # One unreadable answer fails its own slot, so the others still
      # arrive. Pass a chat answer's *body* to keep the usage the provider
      # billed.
      private def parsed_batch_result(index : Int32, custom_id : String?, body : JSON::Any? = nil, *,
                                      parser = self, & : -> Batch::Answer) : Batch::Result
        Batch::Result.new(index: index, result: yield)
      rescue error : Error
        Batch::Result.new(index: index, failure_status: batch_failure(custom_id, error.message),
          billed: billed_batch_usage(body, parser))
      end

      private def billed_batch_usage(body : JSON::Any?, parser) : Batch::Billed?
        return unless body

        tokens = Message.new(**parser.batch_completion_usage(body), role: "assistant", content: nil).tokens
        tokens.to_h.empty? ? nil : Batch::Billed.new(tokens: tokens, model: body["model"]?.try(&.as_s?))
      end

      private def batch_response_succeeded?(response : JSON::Any?) : Bool
        status = response.try(&.as_h?).try(&.["status_code"]?)
        return false unless status

        code = case raw = status.raw
               when Int64   then raw
               when Float64 then raw.to_i64
               when String  then raw.to_i64? || 0_i64
               else              0_i64
               end
        (200..299).includes?(code)
      end

      private def batch_error_message(line : JSON::Any) : String?
        response = line["response"]?.try(&.as_h?)
        body = response.try(&.["body"]?)
        body_error = body.try(&.as_h?).try(&.["error"]?)
        response_error = response.try(&.["error"]?)

        batch_error_value(line["error"]?) ||
          line["error_message"]?.try { |message| Support::JSONValue.string?(message) } ||
          batch_error_value(body_error) ||
          batch_error_value(response_error) ||
          batch_error_value(body)
      end

      private def batch_error_value(error : JSON::Any?) : String?
        case raw = error.try(&.raw)
        when Hash   then raw["message"]?.try { |message| Support::JSONValue.string?(message) }
        when String then raw
        end
      end

      private def single_batch_model!(requests : Array(Hash(String, JSON::Any)), provider_name : String) : String?
        models = requests.map do |request|
          request.fetch("model") { raise KeyError.new(%(Missing hash key: "model")) }
        end.uniq!
        return Support::JSONValue.string?(models.first) if models.size == 1

        raise Error.new("#{provider_name} batch requests must use one model per submission")
      end

      private def batch_payload(request : Hash(String, JSON::Any), *,
                                except : Enumerable(String | Symbol) | String | Symbol | Nil = nil) : Hash(String, JSON::Any)
        excluded = case except
                   in Nil            then [] of String
                   in String, Symbol then [except.to_s]
                   in Enumerable     then except.map(&.to_s).to_a
                   end
        excluded << "stream"
        payload = request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }
        payload.as_h.reject { |key, _| excluded.includes?(key) }
      end
    end

    # :nodoc:
    def inspect_attributes
      {id: id, status: status, raw_status: raw_status, chats: chats.try(&.size), requests: requests.try(&.size)}
    end
  end
end
