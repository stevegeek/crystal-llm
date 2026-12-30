# ported from lib/ruby_llm/video_job.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A VideoJob is an in-flight video generation. `CrystalLLM.animate_later`
  # returns one immediately; poll it with `#refresh` and read the finished
  # clip with `#video`. `CrystalLLM.animate` runs the same job through
  # `#wait`.
  #
  #     job = CrystalLLM.animate_later("a paper boat sailing down a gutter")
  #     job.wait
  #     job.video.try &.save("boat.mp4")
  #
  # Divergence from ruby_llm: what a protocol reads from a poll
  # (`Protocol#parse_video_job_status`) is a `VideoJob::State`, where
  # ruby_llm returns a Hash with the same fields.
  class VideoJob
    include Support::Inspectable
    include Support::DeprecatedJobPredicates

    # The state of a job as a poll reports it: *status* is "pending",
    # "completed", or "failed".
    #
    # :nodoc:
    struct State
      getter status : String
      getter raw : JSON::Any?
      getter error : String?
      getter reported_cost : Float64?
      getter tokens : Tokens?

      def initialize(*, status : String | Symbol, raw = nil, error = nil, reported_cost : Number? = nil,
                     @tokens : Tokens? = nil)
        @status = status.to_s
        @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
        @error = VideoJob.error_text(error)
        @reported_cost = reported_cost.try(&.to_f64)
      end
    end

    # The provider's id for the job.
    getter id : String

    # The job state: "pending", "completed", or "failed".
    getter status : String

    # The id of the model rendering the video.
    getter model : String?

    # The provider's failure message when `#failed?`, or nil.
    getter error : String?

    # The provider's raw response from the last submit or poll.
    getter raw : JSON::Any?

    # The clip length in seconds the request asked for, or nil when it
    # left the length to the provider's default or the job came from
    # `.find`.
    getter duration : Int64 | Float64 | Nil

    # The resolution the request asked for, as the provider spells it,
    # such as `"720p"` or `"1280x720"`, or nil when it left the resolution
    # to the provider's default or the job came from `.find`.
    getter resolution : String?

    @protocol : Protocol
    @reported_cost : Float64?
    @tokens : Tokens?
    @usage_owner : Accounting::Usage::Owner?
    @usage_workflow : Support::Instrumentation::Payload?
    @usage_entry : Accounting::Usage::Entry? = nil
    @video : Video? = nil

    # Submits a video generation job and returns a VideoJob without
    # waiting for the result. Most code calls this through
    # `CrystalLLM.animate_later`. Takes the same arguments as
    # `Video.animate`. The job records its usage, attributed to *owner* or
    # the owner of `CrystalLLM.with_owner`, once it finishes.
    #
    #     job = CrystalLLM.animate_later("a hummingbird in slow motion")
    #     job.id        # => "0eb6910f-a353-4699-9d1e-6a4f7a5b39e2"
    #     job.complete? # => false
    def self.animate_later(prompt : String? = nil,
                           *,
                           model : String? = nil,
                           provider : String | Symbol | Nil = nil,
                           assume_model_exists : Bool = false,
                           context : Context? = nil,
                           with sources = nil,
                           extend source : Video | Protocol::FileSource | Nil = nil,
                           provider_options = nil,
                           metadata = nil,
                           owner : Accounting::Usage::Owner? = nil) : VideoJob
      provider_options = Accounting::Fields.hash(provider_options)
      report = ->(event : Support::Instrumentation::Payload, job : VideoJob) do
        event["job_id"] = job.id
        nil
      end
      Accounting::Operation(VideoJob).new(
        "video_job", model, default: :default_video_model, usage: false, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner, report: report
      ).run(prompt: prompt, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, video_model|
        provider_instance.animate_later(prompt, model: video_model, with: sources, extend: source,
          provider_options: provider_options)
      end
    end

    # Returns a VideoJob reflecting the provider's current state for *id*.
    # Use it to pick a job back up from any process. Pass the `#model` that
    # rendered it: it selects the provider and protocol, and names the
    # usage entry. A job already finished reports its usage here, once per
    # VideoJob object, attributed to the owner of `CrystalLLM.with_owner`.
    #
    #     job = CrystalLLM::VideoJob.find(clip.video_job_id, model: clip.video_model, provider: :xai)
    #     job.video.try &.save("clip.mp4")
    #
    # Pass *context* to use a Context in place of the global configuration.
    def self.find(id : String, *, model : String?, provider : String | Symbol | Nil = nil,
                  assume_model_exists : Bool = false, context : Context? = nil) : VideoJob
      config = context.try(&.config) || CrystalLLM.config
      model_info, provider_instance = Models.resolve(model, provider: provider,
        assume_model_exists: assume_model_exists, config: config)
      provider_instance.find_video_job(id, model: model_info)
    end

    # :nodoc:
    def initialize(*, @id : String, @protocol : Protocol, @model : String? = nil,
                   status : String | Symbol = "pending", raw = nil, error = nil, reported_cost : Number? = nil,
                   @tokens : Tokens? = nil, @duration : Int64 | Float64 | Nil = nil, @resolution : String? = nil)
      @status = status.to_s
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
      @error = VideoJob.error_text(error)
      @reported_cost = reported_cost.try(&.to_f64)
      @usage_owner = Accounting::Usage.owner
      @usage_workflow = Accounting::Usage.workflow
      record_usage
    end

    # What the provider said went wrong, as text.
    #
    # :nodoc:
    def self.error_text(error : String?) : String?
      error
    end

    # :ditto:
    def self.error_text(error : JSON::Any) : String?
      case raw = error.raw
      when Nil    then nil
      when String then raw
      else             error.to_json
      end
    end

    # Returns true while the provider is still rendering the video.
    def pending? : Bool
      status == "pending"
    end

    # Returns true once the job finished, successfully or not.
    def complete? : Bool
      !pending?
    end

    # Returns true when the job finished with a video.
    def succeeded? : Bool
      status == "completed"
    end

    # Returns true when the job finished without a video. `#error` carries
    # the provider's failure message.
    def failed? : Bool
      status == "failed"
    end

    # Re-fetches the job from the provider, updating `#status`, `#error`,
    # and `#raw`. Does nothing once the job is `#complete?`. Returns self.
    def refresh : self
      return self if complete?

      state = @protocol.refresh_video_job(self)
      @status = state.status
      @raw = state.raw
      @error = state.error
      @reported_cost = state.reported_cost
      @tokens = state.tokens
      record_usage
      self
    end

    # Returns the Cost of the job: the amount the provider reported, or its
    # reported tokens at registry prices. Its total is nil while the job is
    # pending, or when the provider reports neither a price nor priced
    # tokens.
    #
    #     job.wait
    #     job.cost.total # => 0.05
    def cost : Cost
      Cost.new(tokens: usage_tokens, model: @tokens ? @protocol.model : nil)
    end

    # Polls the job until it finishes, then returns self. Raises Error
    # when the job fails or *timeout* elapses first. *timeout* and
    # *interval* are seconds and default to the configured
    # `video_generation_timeout` and `video_generation_poll_interval`.
    def wait(*, timeout : Number? = nil, interval : Number? = nil) : self
      timeout ||= @protocol.config.video_generation_timeout
      interval ||= @protocol.config.video_generation_poll_interval
      deadline = Time.instant + timeout.seconds

      until complete?
        remaining = (deadline - Time.instant).total_seconds
        raise Error.new("Video generation timed out after #{timeout} seconds") unless remaining > 0

        sleep({interval.to_f64, remaining}.min.seconds)
        refresh
      end
      raise Error.new("Video generation failed: #{error}") if failed?

      self
    end

    # Returns the finished Video, downloading it from the provider when
    # its API requires that. Returns nil while `#pending?` and raises
    # Error when `#failed?`.
    def video : Video?
      raise Error.new("Video generation failed: #{error}") if failed?
      return unless succeeded?

      @video ||= @protocol.download_video(self).tap do |video|
        video.config = @protocol.config
        entry = @usage_entry
        video.crystal_llm_usage_entries = entry ? [entry] : [] of Accounting::Usage::Entry
      end
    end

    private def record_usage : Nil
      return if pending? || @usage_entry

      entry = Accounting::Usage::Entry.new(
        operation: "video", provider: @protocol.provider.slug, model: model,
        status: succeeded? ? "succeeded" : "failed", tokens: usage_tokens, cost: cost, owner: @usage_owner,
        workflow: @usage_workflow
      )
      @usage_entry = entry
      Accounting::Usage.report(entry, config: @protocol.config)
    end

    private def usage_tokens : Tokens
      @tokens || Tokens.new(reported_cost: @reported_cost)
    end

    # :nodoc:
    def inspect_attributes
      {id: id, status: status, model: model}
    end
  end
end
