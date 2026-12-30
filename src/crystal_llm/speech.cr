# ported from lib/ruby_llm/speech.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A Speech is audio generated from text. `CrystalLLM.speak` returns one.
  # It holds the raw audio bytes along with the model, voice, and format
  # used.
  #
  #     speech = CrystalLLM.speak "Hello, welcome to CrystalLLM!"
  #     speech.save "welcome.mp3"
  #
  # `#save` writes the audio to a path and returns the path.
  class Speech
    include Support::Inspectable
    include Files::Saving
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # Maps audio format names to their MIME types.
    MIME_TYPES = {
      "aac"  => "audio/aac",
      "flac" => "audio/flac",
      "mp3"  => "audio/mpeg",
      "opus" => "audio/opus",
      "pcm"  => "audio/pcm",
      "wav"  => "audio/wav",
    }

    # The raw audio bytes returned by the provider.
    getter data : Bytes

    # The id of the model that generated the audio.
    getter model : String?

    # The voice used for synthesis. When no `voice:` was given, this is the
    # provider default.
    getter voice : String?

    # The audio format name, such as `"mp3"` or `"pcm"`.
    getter format : String

    # The MIME type of the audio, such as `"audio/mpeg"`.
    getter mime_type : String

    @input_tokens : Int64?
    @output_tokens : Int64?
    @characters : Int64?

    # :nodoc:
    def initialize(*, data : Bytes | String, @model : String?, @voice : String? = nil,
                   format : String | Symbol | Nil = "mp3", mime_type : String? = nil, input_tokens : Int? = nil,
                   output_tokens : Int? = nil, characters : Int? = nil)
      @data = data.to_slice
      @format = (format || "mp3").to_s
      @mime_type = mime_type || MIME_TYPES.fetch(@format, "audio/#{@format}")
      @input_tokens = input_tokens.try(&.to_i64)
      @output_tokens = output_tokens.try(&.to_i64)
      @characters = characters.try(&.to_i64)
    end

    # Generates speech for *input* and returns a Speech holding the audio.
    # Uses `config.default_speech_model` unless *model* is given. Pass
    # *provider* and `assume_model_exists: true` to use a model that is not
    # in the registry. *provider_options* takes options in the provider's
    # request vocabulary, such as `instructions:` and `speed:` for OpenAI,
    # and merges them into the request as-is. *owner* attributes the usage
    # to a record, such as a user, and wins over `CrystalLLM.with_owner`.
    #
    #     speech = CrystalLLM.speak "Hello, welcome to CrystalLLM!"
    #     speech.save "welcome.mp3"
    #
    #     CrystalLLM.speak "Welcome back.", voice: "nova"
    #     CrystalLLM.speak "Save this as a WAV file.", format: "wav"
    #     CrystalLLM.speak "Say cheerfully: Have a wonderful day!",
    #       model: "gemini-3.1-flash-tts-preview", provider: :gemini
    #
    # *voice* also takes a Voice, or the id of one, to speak in a custom voice.
    # *voice_sample* speaks in the voice of a recording without creating a
    # Voice first, on Mistral and OpenRouter; other providers raise
    # ArgumentError. It takes a path, a URL, an IO, or an Attachment.
    #
    #     CrystalLLM.speak "Thanks for calling.", voice_sample: "narrator.wav",
    #       model: "voxtral-mini-tts-latest", provider: :mistral
    #
    # Given a block, yields SpeechChunk objects as audio arrives and still
    # returns the complete Speech. Chunks contain consecutive bytes of the
    # recording and are not separate audio files.
    #
    #     File.open("welcome.mp3", "wb") do |file|
    #       CrystalLLM.speak("Welcome back.") { |chunk| file.write(chunk.data) }
    #     end
    #
    # Raises `CrystalLLM::Error` when the selected protocol cannot stream
    # speech, or `CrystalLLM::ModelNotFoundError` if *model* is not in the
    # registry.
    def self.speak(input : String,
                   *,
                   model : String? = nil,
                   provider : String | Symbol | Nil = nil,
                   assume_model_exists : Bool = false,
                   voice : String | Voice | Nil = nil,
                   voice_sample : Protocol::FileSource? = nil,
                   format : String | Symbol | Nil = nil,
                   context : Context? = nil,
                   provider_options = nil,
                   metadata = nil,
                   owner : Accounting::Usage::Owner? = nil,
                   on_chunk : Proc(SpeechChunk, Nil)? = nil) : Speech
      provider_options = Accounting::Fields.hash(provider_options)
      format = format.try(&.to_s)
      voice = voice.id if voice.is_a?(Voice)
      details = ->(event : Support::Instrumentation::Payload, result : Speech) do
        event["voice"] = result.voice
        event["format"] = result.format
        event["audio_bytes"] = result.to_blob.size
        nil
      end
      Accounting::Operation(Speech).new(
        "speech", model, default: :default_speech_model, category: :audio_tokens, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner, details: details
      ).run(input: input, voice: voice, format: format, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata), streaming: !on_chunk.nil?) do |provider_instance, speech_model|
        provider_instance.speak(input, model: speech_model, voice: voice, voice_sample: voice_sample, format: format,
          provider_options: provider_options, on_chunk: on_chunk)
      end
    end

    # :ditto:
    def self.speak(input : String, **options, &block : SpeechChunk ->) : Speech
      speak(input, **options, on_chunk: block)
    end

    # Returns the raw audio bytes. Alias for `#data`, mirroring
    # `Image#to_blob`.
    def to_blob : Bytes
      data
    end

    # Returns provider-reported usage across every attempt. Its fields are
    # nil when the provider did not report any.
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      Tokens.new(input: @input_tokens, output: @output_tokens, characters: @characters)
    end

    # Returns the speech cost across every provider attempt.
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: model_info, category: "audio_tokens")
    end

    # :nodoc:
    def inspect_attributes
      {model: model, voice: voice, format: format, data: "#{data.size} bytes"}
    end
  end
end
