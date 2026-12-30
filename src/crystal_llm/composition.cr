# ported from lib/ruby_llm/composition.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A Composition is music or a sound effect generated from a prompt.
  # `CrystalLLM.compose` returns one. It holds the raw audio bytes along with
  # the model and format used, and any text the model wrote, such as lyrics.
  #
  #     song = CrystalLLM.compose "An upbeat surf rock instrumental"
  #     song.save "surf.mp3"
  #
  # `#save` writes the audio to a path and returns the path.
  class Composition
    include Support::Inspectable
    include Files::Saving
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # The raw audio bytes returned by the provider.
    getter data : Bytes

    # The id of the model that generated the audio.
    getter model : String?

    # The audio format name, such as `"mp3"` or `"wav"`.
    getter format : String

    # The MIME type of the audio, such as `"audio/mpeg"`.
    getter mime_type : String

    # The length in seconds the request asked for, or nil when the model
    # chose it.
    getter duration : Float64?

    # The text the model returned with the audio, such as lyrics or a
    # description of the piece, or nil when it returned none.
    getter text : String?

    @input_tokens : Int64?
    @output_tokens : Int64?

    # :nodoc:
    def initialize(*, data : Bytes | String, @model : String?, format : String | Symbol | Nil = nil,
                   mime_type : String? = nil, duration : Number? = nil, @text : String? = nil,
                   input_tokens : Int? = nil, output_tokens : Int? = nil)
      @data = data.to_slice
      @format = (format || Composition.format_for(mime_type) || "mp3").to_s
      @mime_type = mime_type || Speech::MIME_TYPES.fetch(@format, "audio/#{@format}")
      @duration = duration.try(&.to_f64)
      @input_tokens = input_tokens.try(&.to_i64)
      @output_tokens = output_tokens.try(&.to_i64)
    end

    # Generates music or a sound effect for *prompt* and returns a
    # Composition holding the audio. Uses `config.default_composition_model`
    # unless *model* is given.
    #
    # *duration* asks for a length in seconds, on models that take one.
    # *format* picks the audio format, such as `"mp3"` or `"wav"`. *with*
    # passes reference images or audio on models that accept them.
    # *provider_options* takes options in the provider's request vocabulary
    # and merges them into the request as-is. Pass *provider* and
    # `assume_model_exists: true` to use a model that is not in the registry.
    # *owner* attributes the usage to a record, such as a user, and wins over
    # `CrystalLLM.with_owner`.
    #
    #     song = CrystalLLM.compose "A gentle lo-fi beat with soft piano"
    #     song.save "lofi.mp3"
    #     song.text # => "[Verse 1]\n..."
    #
    #     CrystalLLM.compose "Thunder rolling over a valley",
    #       model: "eleven_text_to_sound_v2", duration: 5
    #
    # Given a block, yields CompositionChunk objects as audio arrives and
    # still returns the complete Composition. Chunks contain consecutive bytes
    # of the recording and are not separate audio files.
    #
    #     File.open("theme.mp3", "wb") do |file|
    #       CrystalLLM.compose("A heroic orchestral theme", model: "music_v1") { |chunk| file.write(chunk.data) }
    #     end
    #
    # Raises ArgumentError when the model's API has no way to carry *duration*
    # or *with*, `CrystalLLM::Error` when the selected protocol cannot stream,
    # or `CrystalLLM::ModelNotFoundError` if *model* is not in the registry.
    def self.compose(prompt : String,
                     *,
                     model : String? = nil,
                     provider : String | Symbol | Nil = nil,
                     assume_model_exists : Bool = false,
                     duration : Number? = nil,
                     format : String | Symbol | Nil = nil,
                     with sources = nil,
                     context : Context? = nil,
                     provider_options = nil,
                     metadata = nil,
                     owner : Accounting::Usage::Owner? = nil,
                     on_chunk : Proc(CompositionChunk, Nil)? = nil) : Composition
      provider_options = Accounting::Fields.hash(provider_options)
      format = format.try(&.to_s)
      duration = duration.try(&.to_f64)
      details = ->(event : Support::Instrumentation::Payload, result : Composition) do
        event["format"] = result.format
        event["audio_bytes"] = result.to_blob.size
        nil
      end
      Accounting::Operation(Composition).new(
        "composition", model, default: :default_composition_model, category: :audio_tokens, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner, details: details
      ).run(prompt: prompt, duration: duration, format: format, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata), streaming: !on_chunk.nil?) do |provider_instance, composition_model|
        provider_instance.compose(prompt, model: composition_model, duration: duration, format: format, with: sources,
          provider_options: provider_options, on_chunk: on_chunk)
      end
    end

    # :ditto:
    def self.compose(prompt : String, **options, &block : CompositionChunk ->) : Composition
      compose(prompt, **options, on_chunk: block)
    end

    # Returns the raw audio bytes. Alias for `#data`.
    def to_blob : Bytes
      data
    end

    # Returns provider-reported usage across every attempt, with the requested
    # `#duration` as its `audio_seconds`. Its fields are nil when the provider
    # did not report any.
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      Tokens.new(input: @input_tokens, output: @output_tokens, audio_seconds: duration)
    end

    # Returns the composition cost across every provider attempt.
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: model_info, category: "audio_tokens")
    end

    # :nodoc:
    def inspect_attributes
      {model: model, format: format, duration: duration, data: "#{data.size} bytes"}
    end

    # :nodoc:
    def self.format_for(mime_type : String?) : String?
      return unless mime_type

      Speech::MIME_TYPES.key_for?(mime_type) || mime_type.split('/').last.lchop("x-")
    end
  end
end
