# ported from lib/ruby_llm/accounting/usage.rb @ ruby_llm 2.3.0
require "socket"
require "openssl"

module CrystalLLM
  # :nodoc:
  module Accounting
    # Internal accounting for physical provider attempts.
    #
    # Divergences from ruby_llm:
    # - Operations, statuses, and pricing categories are Strings, not symbols.
    # - An owner is any object that includes `Usage::Owner`, and the ledger is
    #   a `Usage::Ledger` (ruby_llm duck-types both).
    # - The owner lives in a `FiberLocal`, which fibers started with `spawn`
    #   do not inherit; see `Support::FiberStorage`.
    # - The result accessors are `crystal_llm_usage_entries` (ruby_llm:
    #   `ruby_llm_usage_entries`) and the event is "usage.crystal_llm".
    #
    # :nodoc:
    class Usage
      # Marks a type whose instances usage can be attributed to with
      # `CrystalLLM.with_owner`.
      module Owner
      end

      # Receives every finished usage entry.
      abstract class Ledger
        abstract def record(entry : Entry) : Nil
      end

      OWNER = Support::FiberLocal(Owner).new

      # Where finished entries are recorded, or nil.
      class_property ledger : Ledger? = nil

      def self.owner : Owner?
        OWNER.get
      end

      def self.with_owner(owner : Owner?, &)
        OWNER.with(owner) { yield }
      end

      def self.owned_by(owner : Owner?, &)
        if owner.nil?
          yield
        else
          with_owner(owner) { yield }
        end
      end

      def self.workflow : Support::Instrumentation::Payload?
        Support::Instrumentation.current_workflow
      end

      def self.record(entry : Entry) : Nil
        ledger.try(&.record(entry))
      end

      def self.report(entry : Entry, *, config : Configuration?) : Nil
        record(entry)
        instrument(entry, config: config)
      end

      def self.instrument(entry : Entry, *, config : Configuration?) : Nil
        Support::Instrumentation.with_workflow(entry.workflow || workflow) do
          CrystalLLM.instrument(
            "usage.crystal_llm",
            config: config,
            operation: entry.operation,
            provider: entry.provider,
            model: entry.model,
            status: entry.status,
            tokens: entry.tokens,
            cost: entry.cost,
            owner: entry.owner
          )
        end
      end

      # Shared storage for result objects carrying attempt accounting.
      module Result
        @crystal_llm_usage_entries : Array(Entry)? = nil

        # :nodoc:
        def crystal_llm_usage_entries : Array(Entry)
          @crystal_llm_usage_entries ||= [] of Entry
        end

        # :nodoc:
        def crystal_llm_usage_entries=(entries : Array(Entry))
          @crystal_llm_usage_entries = entries
          if (message = self).is_a?(Message)
            entries.each { |entry| entry.message = message }
          end
          entries
        end

        private def crystal_llm_usage_tokens : Tokens
          Tokens.aggregate(crystal_llm_usage_entries.map(&.tokens.as(Tokens?)))
        end

        private def crystal_llm_usage_cost : Cost
          Cost.aggregate(
            crystal_llm_usage_entries.map(&.cost.as(Cost?)),
            complete: crystal_llm_usage_entries.all?(&.cost_available?)
          )
        end
      end

      # The registry entry of the model a result came from. Includers define
      # `model`, the model id (or nil).
      module ModelInfo
        @model_info : Model? = nil

        # :nodoc:
        def model_info=(model_info : Model?)
          @model_info = model_info
        end

        # :nodoc:
        def model_info : Model?
          @model_info ||= model.try { |id| CrystalLLM.models.find(id) }
        rescue ModelNotFoundError
          nil
        end
      end

      # One physical provider request attempt and its accounting facts.
      class Entry
        OPERATIONS = %w[
          chat embedding moderation image speech transcription ocr rerank judgment video research code_execution
          composition search fetch
        ]
        STATUSES = %w[pending succeeded failed cancelled]

        getter operation : String
        getter provider : String
        getter model : String?
        getter status : String
        getter tokens : Tokens
        getter owner : Owner?
        getter workflow : Support::Instrumentation::Payload?
        property message : Message?

        @cost : Cost?

        include Support::Inspectable

        # :nodoc:
        def inspect_attributes
          {operation: operation, provider: provider, model: model, status: status, tokens: tokens}
        end

        def initialize(*, operation : String | Symbol, provider : String | Symbol, model : String?,
                       status : String | Symbol = "pending", tokens : Tokens? = nil, cost : Cost? = nil,
                       message : Message? = nil, owner : Owner? = nil,
                       workflow : Support::Instrumentation::Payload? = nil)
          @operation = operation.to_s
          @provider = provider.to_s
          @model = model
          @status = status.to_s
          @tokens = tokens || Tokens.new
          @cost = cost
          @message = message
          @owner = owner
          @workflow = workflow
          validate!
        end

        def cost : Cost
          @cost ||= Cost.new(tokens: tokens)
        end

        def pending? : Bool
          status == "pending"
        end

        def succeeded? : Bool
          status == "succeeded"
        end

        def failed? : Bool
          status == "failed"
        end

        def cancelled? : Bool
          status == "cancelled"
        end

        def usage_available? : Bool
          !tokens.to_h.empty?
        end

        def cost_available? : Bool
          !cost.total.nil?
        end

        def to_h : Hash(String, JSON::Any)
          {
            "operation" => JSON::Any.new(operation),
            "provider"  => JSON::Any.new(provider),
            "model"     => JSON::Any.new(model),
            "status"    => JSON::Any.new(status),
            "tokens"    => JSON::Any.new(tokens.to_h),
            "cost"      => JSON::Any.new(cost.to_h),
          }
        end

        # :nodoc:
        def finish(*, status : String | Symbol, tokens : Tokens? = nil, cost : Cost? = nil) : self
          @status = status.to_s
          @tokens = tokens || Tokens.new
          @cost = cost
          validate!
          self
        end

        private def validate! : Nil
          unless OPERATIONS.includes?(operation)
            raise ArgumentError.new("Unknown usage operation: #{operation.inspect}")
          end
          raise ArgumentError.new("Unknown usage status: #{status.inspect}") unless STATUSES.includes?(status)
        end
      end

      # Tracks the physical transport attempts belonging to one operation.
      #
      # :nodoc:
      class Tracker
        CATEGORY_BY_OPERATION = {
          "chat"          => "text_tokens",
          "embedding"     => "embeddings",
          "moderation"    => "text_tokens",
          "image"         => "images",
          "speech"        => "audio_tokens",
          "composition"   => "audio_tokens",
          "transcription" => "audio_tokens",
          "ocr"           => "text_tokens",
          "rerank"        => "embeddings",
          "judgment"      => "text_tokens",
          "search"        => "search_units",
          "fetch"         => "search_units",
        }

        TLS_HANDSHAKE_FAILURE = /\ASSL_connect|does not match the server certificate/

        getter entries : Array(Entry)

        @answered : Entry? = nil

        def initialize(*, operation : String | Symbol, @provider : Provider, model : Model?,
                       @config : Configuration, @on_finish : Proc(Entry, Nil)? = nil, @model_id : String? = nil)
          @operation = operation.to_s
          @model_info = model
          @entries = [] of Entry
          @pending = [] of Entry
          @observed_output_details = {} of Entry => Hash(String, Int64?)
          @observed_input_details = {} of Entry => Hash(String, Int64?)
        end

        def start : Entry
          entry = Entry.new(operation: @operation, provider: @provider.slug,
            model: @model_id || @model_info.try(&.id), owner: Usage.owner, workflow: Usage.workflow)
          @entries << entry
          @pending << entry
          entry
        end

        # Notes that the provider started answering the latest attempt, and
        # takes the usage *chunk* reports, if it reports any.
        def observe(chunk) : Nil
          @answered = @pending.last?
          if chunk.responds_to?(:tokens)
            tokens = chunk.tokens
            observe_tokens(tokens) if tokens
          end
        end

        # Keeps the usage a response reported for the current attempt, so an
        # attempt that fails after the provider answered, such as a blocked
        # one, still records what it billed. *input_details* and
        # *output_details* split image tokens as `Cost.new` takes them.
        def observe_tokens(tokens : Tokens, *, input_details = nil, output_details = nil) : Nil
          entry = @pending.last?
          return unless entry

          Cost.normalize_details(input_details).try { |details| @observed_input_details[entry] = details }
          Cost.normalize_details(output_details).try { |details| @observed_output_details[entry] = details }

          entry.finish(status: "pending", tokens: entry.tokens.merge(tokens))
        end

        def fail_attempt(entry : Entry?, error : Exception) : Nil
          return unless entry && entry.pending?

          status = error.is_a?(CancelledError) ? "cancelled" : "failed"
          finish(entry, status: status, tokens: failure_tokens(entry, error))
        end

        def fail_pending(error : Exception) : Nil
          @pending.dup.each { |entry| fail_attempt(entry, error) }
        end

        def cancel_pending : Nil
          @pending.dup.each { |entry| finish(entry, status: "cancelled", tokens: entry.tokens) }
        end

        # Settles the pending attempts with the usage of *result* and attaches
        # the entries to it. Returns *result*.
        def succeed(result : T) : T forall T
          if result.is_a?(Array)
            result.each { |item| assign_model_info(item) }
            # A request that produced several results, like a multi-image
            # generation, is billed once: the first result carries the call.
            settle(result.first?)
          else
            assign_model_info(result)
            settle(result)
          end
          result
        end

        def succeed_attempts(*, tokens : Array(Tokens?)) : Nil
          @pending.dup.each_with_index do |entry, index|
            finish(entry, status: "succeeded", tokens: tokens[index]?)
          end
        end

        # Records usage another model ran up within the current attempt, ahead
        # of it, so the last entry still names the requested model.
        def add(*, model : String, tokens : Tokens) : Nil
          entry = Entry.new(operation: @operation, provider: @provider.slug, model: model,
            owner: Usage.owner, workflow: Usage.workflow)
          @entries.unshift(entry)
          finish(entry, status: "succeeded", tokens: tokens, model: find_model(model))
        end

        private def assign_model_info(item) : Nil
          if item.responds_to?(:model_info=) && item.responds_to?(:model)
            item.model_info = result_model(item.model)
          end
        end

        private def settle(billed) : Nil
          pending = @pending.dup
          if pending.empty?
            attach_to_result(billed)
            return
          end

          tokens = billed.responds_to?(:tokens) ? billed.tokens : nil
          cost = billed.responds_to?(:cost) ? billed.cost : nil
          pending[0...-1].each do |entry|
            finish(entry, status: "succeeded", tokens: Tokens.new)
          end
          finish(pending.last, status: "succeeded", tokens: tokens || Tokens.new, cost: cost)
          attach_to_result(billed)
        end

        private def result_model(model : String?) : Model?
          model_info = @model_info
          return model_info if model.nil? || model == model_info.try(&.id)
          return model_info if model_info.try(&.configured_prices?)

          find_model(model) || model_info
        end

        private def find_model(id : String) : Model?
          CrystalLLM.models.find(id, provider: @provider.slug, config: @config)
        rescue ModelNotFoundError
          nil
        end

        # A request that never reached the provider, or that the provider
        # refused before running it, cannot have been billed; possibly-billed
        # failures keep their usage unknown.
        private def failure_tokens(entry : Entry, error : Exception) : Tokens
          return entry.tokens unless @model_info
          return entry.tokens if entry.usage_available? || (!never_sent?(entry, error) && !refused?(entry, error))

          Tokens.new(input: 0, output: 0)
        end

        # Divergence: ruby_llm inspects the exception Faraday wrapped
        # (connection refused, host or network unreachable, name resolution,
        # an open timeout, or a failed TLS handshake). Crystal raises those
        # directly, and the transport keeps them as the `cause` of its
        # ConnectionError: `Socket::ConnectError`, `Socket::Addrinfo::Error`,
        # `Transport::OpenTimeoutError` (a connection that timed out before
        # it opened), and `OpenSSL::SSL::Error`.
        private def never_sent?(entry : Entry, error : Exception) : Bool
          return false if entry.same?(@answered)

          cause = transport_error(error)
          return false unless cause

          cause.is_a?(Socket::ConnectError) || cause.is_a?(Socket::Addrinfo::Error) ||
            cause.is_a?(Transport::OpenTimeoutError) ||
            (cause.is_a?(OpenSSL::SSL::Error) && !!(cause.message.try(&.matches?(TLS_HANDSHAKE_FAILURE))))
        end

        private def transport_error(error : Exception) : Exception?
          error.is_a?(ConnectionError) ? error.cause : error
        end

        private def refused?(entry : Entry, error : Exception) : Bool
          return false unless error.is_a?(Error)

          status = error.response.try(&.status)
          return false unless status

          (400..499).includes?(status) || ((500..599).includes?(status) && !entry.same?(@answered))
        end

        private def finish(entry : Entry, *, status : String, tokens : Tokens?, cost : Cost? = nil,
                           model : Model? = @model_info) : Nil
          input_details = @observed_input_details.delete(entry)
          output_details = @observed_output_details.delete(entry)
          cost = (cost if cost && (cost.total || cost.detailed_tokens?)) || Cost.new(
            tokens: tokens,
            model: model,
            category: CATEGORY_BY_OPERATION[@operation],
            input_details: input_details,
            output_details: output_details
          )
          entry.finish(status: status, tokens: tokens, cost: cost)
          @pending.delete(entry)
          if on_finish = @on_finish
            on_finish.call(entry)
            Usage.instrument(entry, config: @config)
          else
            Usage.report(entry, config: @config)
          end
        end

        private def attach_to_result(result) : Nil
          result.crystal_llm_usage_entries = entries if result.responds_to?(:crystal_llm_usage_entries=)
        end
      end
    end
  end
end
