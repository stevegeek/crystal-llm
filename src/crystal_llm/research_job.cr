# ported from lib/ruby_llm/research_job.rb @ ruby_llm 2.2.3
module CrystalLLM
  # A hosted, single-turn research task. `CrystalLLM.research_later` returns
  # a job immediately; `#wait` polls it and `#message` returns its report.
  # The provider's agent identity is separate from an inference model.
  #
  #     job = CrystalLLM.research_later(question, provider: provider, agent: agent_id)
  #     job.wait
  #     puts job.message.try(&.content)
  #
  # Divergences from ruby_llm:
  # - What a protocol reads from a submission, a poll, or a cancellation is
  #   a `ResearchJob::State`, where ruby_llm passes a Hash with the same
  #   fields.
  # - Statuses and the provider slug are Strings.
  # - There is no `InterruptedError`: Crystal has no Interrupt exception to
  #   rescue (a signal is delivered to a handler, not raised in the fiber
  #   that waits), so a blocking `research` cannot cancel its job when the
  #   process is interrupted.
  # - `research` raises `ResearchJob::Error` when the job finishes without
  #   a report, where ruby_llm returns nil.
  # - `ResearchJob::Error.new` takes `job:` optionally (see there).
  class ResearchJob
    include Support::Inspectable
    include Support::DeprecatedJobPredicates

    # :nodoc:
    private class DeadlineExpired < Exception; end

    # A research failure that retains the job for inspection or recovery.
    class Error < CrystalLLM::Error
      @job : ResearchJob?

      # The research job, including its remote ID and last known state.
      def job : ResearchJob
        @job || raise ArgumentError.new("This research error was built without its job")
      end

      # Creates an error retaining *job* and the optional HTTP response.
      #
      # ruby_llm requires *job*. It is optional here so that this class is
      # built like every other `CrystalLLM::Error` (code that instantiates
      # an error class it was handed compiles against all of them);
      # CrystalLLM itself always gives one.
      def initialize(message : String? = nil, *, @job : ResearchJob? = nil, response : Transport::Response? = nil,
                     cause : Exception? = nil)
        super(message, response: response, cause: cause)
      end
    end

    # Raised when polling exceeds its deadline. The independent job may
    # still be running; `Error#job` retains its ID.
    class TimeoutError < Error; end

    # The state of a task as its provider reports it: *status* is
    # "pending", "completed", "incomplete", "failed", or "cancelled".
    #
    # :nodoc:
    struct State
      getter status : String
      getter raw : JSON::Any?
      getter error : String?
      getter message : Message?
      getter tokens : Tokens?

      def initialize(*, status : String | Symbol, raw = nil, @error : String? = nil, @message : Message? = nil,
                     @tokens : Tokens? = nil)
        @status = status.to_s
        @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
      end
    end

    # The provider-assigned job ID.
    getter id : String

    # The provider slug.
    getter provider : String

    # The hosted agent's identity, separate from a model ID.
    getter agent : String?

    # The normalized state: "pending", "completed", "incomplete", "failed",
    # or "cancelled".
    getter status : String

    # The provider's failure explanation, if any.
    getter error : String?

    # The original provider response from submission or the latest poll.
    getter raw : JSON::Any?

    # The error from an unsuccessful automatic cancellation attempt, if any.
    getter cancellation_error : Exception?

    # Returns the provider-reported task usage. Unreported fields are nil.
    getter tokens : Tokens

    @protocol : Protocol
    @message : Message?
    @usage_owner : Accounting::Usage::Owner?
    @usage_workflow : Support::Instrumentation::Payload?

    # Submits one research task without waiting. *provider* and *agent*
    # are required; *with* attaches documents or images where supported.
    # *provider_tools* accepts an array of aliases or a Hash of aliases
    # and their options, as on `Chat#with_provider_tools`. The job records
    # its usage, attributed to *owner* or the owner of
    # `CrystalLLM.with_owner`, when it finishes.
    def self.research_later(prompt : String, *, provider : String | Symbol, agent : String, with sources = nil,
                            provider_tools = nil, context : Context? = nil, provider_options = nil,
                            metadata = nil, owner : Accounting::Usage::Owner? = nil) : ResearchJob
      config = context.try(&.config) || CrystalLLM.config
      instance = Provider.resolve!(provider).new(config)
      provider_options = Accounting::Fields.hash(provider_options)
      tools = provider_tool_entries(provider_tools)
      CrystalLLM.instrument("research_job.crystal_llm", config: config, provider: instance.slug, agent: agent,
        prompt: prompt, metadata: Accounting::Fields.hash?(metadata)) do |event|
        job = Accounting::Usage.owned_by(owner) do
          instance.research_later(prompt, agent: agent, with: sources, provider_tools: tools,
            provider_options: provider_options)
        end
        event["job_id"] = job.id
        event["status"] = job.status
        job
      end
    end

    # Runs a research task and returns its Message. On a timeout or a
    # failure, attempts to cancel the remote task before raising an error
    # retaining the job. *timeout* and *interval* are seconds.
    def self.research(prompt : String, *, timeout : Number = 600, interval : Number = 5, **options) : Message
      validate_polling_options(timeout, interval)
      job = nil
      begin
        job = research_later(prompt, **options)
        job.wait(timeout: timeout, interval: interval).message ||
          raise Error.new("Research finished without a report (job #{job.id})", job: job)
      rescue error : Exception
        job ||= error.job if error.is_a?(Error)
        raise error unless job

        job.attempt_cancellation
        raise error if error.is_a?(Error)

        response = error.is_a?(CrystalLLM::Error) ? error.response : nil
        raise Error.new("Research failed: #{error.message} (job #{job.id})", job: job, response: response,
          cause: error)
      end
    end

    # Retrieves an existing task by ID without submitting another one.
    # Use the same provider configuration that created the task.
    def self.find(id : String, *, provider : String | Symbol, context : Context? = nil) : ResearchJob
      config = context.try(&.config) || CrystalLLM.config
      Provider.resolve!(provider).new(config).find_research_job(id)
    end

    # :nodoc:
    def self.validate_polling_options(timeout : Number, interval : Number) : Nil
      return if {timeout, interval}.all? { |value| value > 0 && value.to_f64.finite? }

      raise ArgumentError.new("Research timeout and interval must be positive finite numbers")
    end

    # The tools of a request as the protocols take them: nil when none were
    # asked for, entries otherwise.
    private def self.provider_tool_entries(tools : Nil) : Nil
      nil
    end

    private def self.provider_tool_entries(tools : Array(Tools::ProviderTools::Entry)) : Array(Tools::ProviderTools::Entry)
      tools
    end

    private def self.provider_tool_entries(tools : Hash | NamedTuple) : Array(Tools::ProviderTools::Entry)
      Tools::ProviderTools.entries(Accounting::Fields.hash(tools))
    end

    private def self.provider_tool_entries(tools : Enumerable) : Array(Tools::ProviderTools::Entry)
      tools.map { |tool| Tools::ProviderTools.normalize_positional(tool) }.to_a
    end

    # :nodoc:
    def initialize(*, @id : String, provider : String | Symbol, @agent : String?, @protocol : Protocol,
                   status : String | Symbol, raw = nil, error : String? = nil, message : Message? = nil,
                   tokens : Tokens? = nil)
      @provider = provider.to_s
      @usage_owner = Accounting::Usage.owner
      @usage_workflow = Accounting::Usage.workflow
      @status = "pending"
      @tokens = Tokens.new
      apply_state(State.new(status: status, raw: raw, error: error, message: message, tokens: tokens))
    end

    # :nodoc:
    def self.new(state : State, *, id : String, provider : String | Symbol, agent : String?,
                 protocol : Protocol) : ResearchJob
      new(id: id, provider: provider, agent: agent, protocol: protocol, status: state.status, raw: state.raw,
        error: state.error, message: state.message, tokens: state.tokens)
    end

    # Returns whether the task is waiting or running.
    def pending? : Bool
      status == "pending"
    end

    # Returns whether the task reached any terminal state.
    def complete? : Bool
      !pending?
    end

    # Returns whether the task finished with a complete report.
    def succeeded? : Bool
      status == "completed"
    end

    # Returns whether the provider stopped before completing the report.
    def incomplete? : Bool
      status == "incomplete"
    end

    # Returns whether the provider reported failure.
    def failed? : Bool
      status == "failed"
    end

    # Returns whether the provider confirmed cancellation.
    def cancelled? : Bool
      status == "cancelled"
    end

    # Fetches the latest state and returns self. Does nothing after the
    # task finishes. *timeout* limits this request in seconds.
    def refresh(*, timeout : Number? = nil) : self
      ResearchJob.validate_polling_options(timeout, 1) unless timeout.nil?
      unless complete?
        limit = timeout.try(&.to_f64)
        state = request_with_timeout(limit) { @protocol.refresh_research_job(self, timeout: limit) }
        apply_state(state)
      end
      self
    end

    # Polls until a terminal state and returns self. A timeout leaves the
    # independent task running and raises TimeoutError with this job.
    # Incomplete reports remain available through `#message`.
    def wait(*, timeout : Number = 600, interval : Number = 5) : self
      ResearchJob.validate_polling_options(timeout, interval)
      deadline = Time.instant + timeout.seconds
      until complete?
        remaining = (deadline - Time.instant).total_seconds
        raise TimeoutError.new("Research timed out (job #{id})", job: self) unless remaining > 0

        refresh(timeout: remaining)
        left = (deadline - Time.instant).total_seconds
        sleep({interval.to_f64, left}.min.seconds) if pending? && left > 0
      end
      raise Error.new("Research #{status}: #{error} (job #{id})", job: self) if failed? || cancelled?

      self
    end

    # Requests cancellation and returns self. Only the provider's response
    # can confirm cancellation; this does not delete stored task data.
    def cancel(*, timeout : Number = 5) : self
      ResearchJob.validate_polling_options(timeout, 1)
      unless complete?
        limit = timeout.to_f64
        state = request_with_timeout(limit) { @protocol.cancel_research_job(self, timeout: limit) }
        apply_state(state)
      end
      self
    end

    # Returns the report, or nil while pending. An incomplete report has
    # `Message#finish_reason` "max_tokens". Raises Error for failed or
    # cancelled tasks.
    def message : Message?
      raise Error.new("Research #{status}: #{error} (job #{id})", job: self) if failed? || cancelled?

      @message
    end

    # Returns the reported cost, or unknown cost when the provider supplies
    # no price. Agent IDs are never used to look up model token prices.
    def cost : Cost
      recorded = {} of String => JSON::Any
      tokens.reported_cost.try { |total| recorded["total"] = JSON::Any.new(total) }
      Cost.from_h(recorded, tokens: tokens)
    end

    # Tries to cancel the task, keeping what went wrong in
    # `cancellation_error`.
    #
    # :nodoc:
    def attempt_cancellation : Nil
      cancel(timeout: 5)
    rescue error : Exception
      @cancellation_error = error
    end

    private def request_with_timeout(timeout : Float64?, &block : -> State) : State
      timeout ? within_deadline(timeout, &block) : block.call
    rescue error : DeadlineExpired | IO::TimeoutError
      raise request_timed_out(error)
    rescue error : Error
      raise error
    rescue error : ConnectionError
      raise error.timeout? ? request_timed_out(error) : request_failed(error)
    rescue error : CrystalLLM::Error | IO::Error
      raise request_failed(error)
    end

    # Ruby's `Timeout.timeout`: the request runs in a fiber of its own, and
    # is left behind when the deadline passes first.
    private def within_deadline(timeout : Float64, &block : -> State) : State
      outcome = Channel(State | Exception).new(1)
      storage = Support::FiberStorage.snapshot
      spawn do
        Support::FiberStorage.inherit(storage) do
          outcome.send(begin
            block.call
          rescue error : Exception
            error
          end)
        end
      end

      select
      when result = outcome.receive
        raise result if result.is_a?(Exception)

        result
      when timeout(timeout.seconds)
        raise DeadlineExpired.new
      end
    end

    private def request_timed_out(cause : Exception) : TimeoutError
      TimeoutError.new("Research request timed out (job #{id})", job: self, cause: cause)
    end

    private def request_failed(error : Exception) : Error
      response = error.is_a?(CrystalLLM::Error) ? error.response : nil
      @raw = response.body if response
      Error.new("Research request failed: #{error.message} (job #{id})", job: self, response: response,
        cause: error)
    end

    @observed = false

    # Each object records its job's usage once: when it first sees the job
    # finished, at construction or on a later refresh.
    private def apply_state(state : State) : Nil
      observed_finish = (!@observed || pending?) && state.status != "pending"
      @observed = true
      @status = state.status
      @raw = state.raw
      @error = state.error
      @message = state.message
      @tokens = state.tokens || @message.try(&.tokens) || Tokens.new
      record_usage if observed_finish
    end

    private def record_usage : Nil
      status = case @status
               when "completed", "incomplete" then "succeeded"
               when "cancelled"               then "cancelled"
               else                                "failed"
               end
      entry = Accounting::Usage::Entry.new(operation: "research", provider: provider, model: agent, status: status,
        tokens: tokens, cost: cost, owner: @usage_owner, workflow: @usage_workflow)
      Accounting::Usage.report(entry, config: @protocol.config)
    end

    # :nodoc:
    def inspect_attributes
      {id: id, provider: provider, agent: agent, status: status}
    end
  end
end
