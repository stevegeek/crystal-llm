# ported from lib/ruby_llm/video.rb @ ruby_llm 2.2.3
module CrystalLLM
  # A Video is a generated clip. Save it with `#save` or read the raw bytes
  # with `#to_blob`. Both handle hosted URLs and inline data.
  #
  #     video = CrystalLLM.animate("a paper boat sailing down a rainy gutter")
  #     video.save("boat.mp4")
  #
  # `#save` writes the binary video to a path, expanding it first, and
  # returns the path as given.
  class Video
    include Support::Inspectable
    include Files::Saving
    include Accounting::Usage::Result

    # The URL of the hosted video, for providers that return one, or nil.
    getter url : String?

    # The raw video bytes, returned inline or downloaded with the
    # provider's credentials, or nil when the video is hosted at `#url`.
    getter data : Bytes?

    # The MIME type of the video, such as `"video/mp4"`.
    getter mime_type : String?

    # The id of the model that generated the video.
    getter model : String?

    # The clip length in seconds, when the provider reports one.
    getter duration : Float64?

    # The provider's raw job response, for provider-specific fields such
    # as reported cost.
    getter raw : JSON::Any?

    @config : Configuration? = nil

    # Generates a video from *prompt*, blocks until the provider finishes
    # rendering it, and returns a Video. Most code calls this through
    # `CrystalLLM.animate`. Video generation is asynchronous on every
    # provider, so this submits a job with `VideoJob.animate_later` and
    # polls until it is done, honoring `config.video_generation_timeout`
    # and `config.video_generation_poll_interval`.
    #
    # *model* selects the video model and defaults to the configured
    # `default_video_model`. *provider* forces a specific provider, and
    # *assume_model_exists* skips the registry lookup. *with* passes a
    # reference image or a video to edit on models that support it. Models
    # driven by image and audio input can omit the prompt and pass both
    # attachments through *with*. *extend* continues a source video
    # instead. It accepts a Video, file path, URL, or Attachment and cannot
    # be combined with *with*. *provider_options* takes options in the
    # provider's request vocabulary, such as durations and resolutions,
    # and merges them into the request as-is. *context* supplies a Context
    # whose configuration replaces the global one. *metadata* is included
    # in the instrumentation payload. *owner* attributes the usage to a
    # record, such as a user, and wins over `CrystalLLM.with_owner`.
    #
    #     video = CrystalLLM.animate("a hummingbird in slow motion", model: "gemini-omni-1.2-flash")
    #
    #     CrystalLLM.animate(
    #       "Make the waterfall crash down",
    #       model: "grok-imagine-video-1.5",
    #       with: "waterfall.png",
    #       provider_options: {duration: 5}
    #     )
    def self.animate(prompt : String? = nil,
                     *,
                     model : String? = nil,
                     provider : String | Symbol | Nil = nil,
                     assume_model_exists : Bool = false,
                     context : Context? = nil,
                     with sources = nil,
                     extend source : Video | Protocol::FileSource | Nil = nil,
                     provider_options = nil,
                     metadata = nil,
                     owner : Accounting::Usage::Owner? = nil) : Video
      config = context.try(&.config) || CrystalLLM.config
      model ||= config.default_video_model
      provider_options = Accounting::Fields.hash(provider_options)
      metadata = Accounting::Fields.hash?(metadata)

      CrystalLLM.instrument("video.crystal_llm", config: config, model: model, prompt: prompt,
        provider_options: provider_options, metadata: metadata) do |event|
        job = VideoJob.animate_later(prompt, model: model, provider: provider,
          assume_model_exists: assume_model_exists, context: context, with: sources, extend: source,
          provider_options: provider_options, metadata: metadata, owner: owner)
        event["model"] = job.model
        event["job_id"] = job.id
        job.wait
        result = job.video || raise Error.new("Video generation finished without a video")
        event["result"] = result
        event["response_model"] = result.model
        result
      end
    end

    # Set by the protocol that generated the video, so a Context's
    # connection settings reach `#to_blob`.
    #
    # :nodoc:
    def config=(config : Configuration?)
      @config = config
    end

    # :nodoc:
    def config : Configuration
      @config || CrystalLLM.config
    end

    # :nodoc:
    def initialize(*, @url : String? = nil, data : Bytes | String | Nil = nil, @mime_type : String? = nil,
                   @model : String? = nil, duration : Number? = nil, raw = nil)
      @data = data.try(&.to_slice)
      @duration = duration.try(&.to_f64)
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
    end

    # Returns the usage the provider reported for the job that rendered
    # the video.
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      Tokens.new
    end

    # Returns the Cost of the job that rendered the video: the amount the
    # provider reported, or its reported tokens at registry prices. Its
    # total is nil when the provider reports neither a price nor priced
    # tokens.
    #
    #     video = CrystalLLM.animate("a paper boat")
    #     video.cost.total # => 0.05
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens)
    end

    # Returns the raw binary video bytes, downloading from `#url` when the
    # provider returned a hosted video.
    #
    #     video_bytes = video.to_blob
    def to_blob : Bytes
      if data = @data
        data
      elsif url = @url
        Transport::Connection.download(url, config)
      else
        raise Error.new("Video has neither data nor a URL")
      end
    end

    # :nodoc:
    def inspect_attributes
      {
        model:     model,
        mime_type: mime_type,
        url:       url,
        data:      data.try { |data| "#{data.size} bytes" },
        duration:  duration,
      }
    end
  end
end
