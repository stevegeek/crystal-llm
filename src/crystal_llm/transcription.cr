# ported from lib/ruby_llm/transcription.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A Transcription is text produced from spoken audio.
  # `CrystalLLM.transcribe` returns one. It holds the transcript along with
  # any metadata the provider reports, such as language, duration, and timed
  # segments.
  #
  #     transcription = CrystalLLM.transcribe("meeting.wav")
  #     transcription.text  # => "Welcome to today's meeting..."
  #     transcription.model # => "gpt-transcribe"
  class Transcription
    include Support::Inspectable
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # The transcribed text.
    getter text : String?

    # The id of the model that produced the transcription.
    getter model : String?

    # The language of the audio, or nil when the provider does not report
    # it.
    getter language : String?

    # The audio duration in seconds, or nil when the provider does not
    # report it.
    getter duration : Float64?

    # The timed segments of the transcript as an array of Segment objects,
    # or nil when the provider does not return segments. Diarization
    # models add a speaker label to each segment.
    getter segments : Array(Segment)?

    # Word timing and speaker labels as an array of Segment objects, or
    # nil when the provider does not return them. Request timing with
    # `timestamps:`.
    getter words : Array(Segment)?

    @input_tokens : Int64?
    @output_tokens : Int64?
    @cache_read_tokens : Int64?
    @audio_seconds : Float64?
    @reported_cost : Float64?

    # A language hint: one language code, or the candidates to identify the
    # spoken one from.
    alias Language = String | Array(String)

    # *language* as a list, for a provider that takes several.
    #
    # :nodoc:
    def self.languages(language : Language?) : Array(String)?
      language.is_a?(String) ? [language] : language
    end

    # *language* as a field of a multipart form, which repeats the field for
    # several candidates.
    #
    # :nodoc:
    def self.language_field(language : Language?) : Transport::Multipart::Value
      return language unless language.is_a?(Array)

      language.map(&.as(Transport::Multipart::Value))
    end

    # *language* when it is one language: candidates do not tell which of
    # them was spoken.
    #
    # :nodoc:
    def self.known_language(language : Language?) : String?
      language.as?(String)
    end

    # :nodoc:
    def initialize(*, @text : String?, @model : String?, @language : String? = nil, duration : Number? = nil,
                   segments = nil, words = nil, input_tokens : Int? = nil, output_tokens : Int? = nil,
                   audio_seconds : Number? = nil, reported_cost : Number? = nil, cache_read_tokens : Int? = nil)
      @duration = duration.try(&.to_f64)
      @segments = Segment.wrap(segments)
      @words = Segment.wrap(words)
      @input_tokens = input_tokens.try(&.to_i64)
      @output_tokens = output_tokens.try(&.to_i64)
      @cache_read_tokens = cache_read_tokens.try(&.to_i64)
      @audio_seconds = audio_seconds.try(&.to_f64)
      @reported_cost = reported_cost.try(&.to_f64)
    end

    # Returns usage aggregated across every provider attempt.
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      Tokens.new(input: @input_tokens, output: @output_tokens, cache_read: @cache_read_tokens,
        audio_seconds: @audio_seconds, reported_cost: @reported_cost)
    end

    # Returns the transcription cost across every provider attempt.
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: model_info, category: "audio_tokens")
    end

    # Transcribes *audio_file* and returns a Transcription. The file may be
    # a path, URL, IO object, or Attachment. Uses
    # `config.default_transcription_model` unless *model* is given. Pass
    # *provider* and `assume_model_exists: true` to use a model that is not
    # in the registry.
    #
    #     CrystalLLM.transcribe("meeting.wav")
    #     CrystalLLM.transcribe("entrevista.mp3", language: "es")
    #     CrystalLLM.transcribe(
    #       "team-meeting.wav",
    #       model: "gpt-4o-transcribe-diarize",
    #       speaker_names: ["Alice", "Bob"],
    #       speaker_references: ["alice-voice.wav", "bob-voice.wav"]
    #     )
    #
    # *language* hints at the spoken language using the provider's accepted
    # ISO 639-1 or BCP-47 language code. Some providers also take an Array
    # of candidate languages and report the one spoken as `#language`.
    # *prompt* gives the model vocabulary
    # or formatting guidance, and *temperature* adjusts sampling. *format*
    # selects the transcript format in the provider's own vocabulary: OpenAI
    # takes values such as `"text"`, `"verbose_json"`, or `"diarized_json"`,
    # while Gemini takes a MIME type such as `"text/plain"`.
    # *speaker_names* and *speaker_references* label the speakers on models
    # that support diarization; references may be paths, URLs, IO objects,
    # or Attachments. Option support depends on the selected model and
    # provider. *timestamps* requests `:word` timestamps. Some providers
    # also accept `:segment` or `:character`; unsupported granularities
    # raise ArgumentError. *provider_options* takes options in the
    # provider's request vocabulary and merges them into the rendered
    # request as-is. *owner* attributes the usage to a record, such as a
    # user, and wins over `CrystalLLM.with_owner`.
    #
    # Given a block, the transcript streams: each TranscriptionChunk is
    # yielded as it arrives and the completed Transcription is still
    # returned. Partial chunks replace earlier tentative text; only `delta`
    # fields append to the committed transcript.
    #
    #     transcription = CrystalLLM.transcribe("meeting.wav", model: "gpt-4o-transcribe") do |chunk|
    #       print chunk.delta
    #     end
    #
    # Raises `CrystalLLM::ModelNotFoundError` if *model* is not in the
    # registry, and `CrystalLLM::Error` when a block is given to a provider
    # that does not stream transcriptions.
    def self.transcribe(audio_file : Protocol::FileSource,
                        *,
                        model : String? = nil,
                        language : Language? = nil,
                        provider : String | Symbol | Nil = nil,
                        assume_model_exists : Bool = false,
                        context : Context? = nil,
                        prompt : String? = nil,
                        temperature : Number? = nil,
                        format : String? = nil,
                        timestamps : String | Symbol | Nil = nil,
                        speaker_names : Array(String)? = nil,
                        speaker_references = nil,
                        provider_options = nil,
                        metadata = nil,
                        owner : Accounting::Usage::Owner? = nil,
                        on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : Transcription
      provider_options = Accounting::Fields.hash(provider_options)
      temperature = temperature.try(&.to_f64)
      Accounting::Operation(Transcription).new(
        "transcription", model, default: :default_transcription_model, category: :audio_tokens, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner
      ).run(streaming: !on_chunk.nil?, language: language, temperature: temperature,
        provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, transcription_model|
        provider_instance.transcribe(audio_file, model: transcription_model, language: language, format: format,
          timestamps: timestamps, speaker_names: speaker_names, speaker_references: speaker_references,
          provider_options: provider_options, prompt: prompt, temperature: temperature, on_chunk: on_chunk)
      end
    end

    # :ditto:
    def self.transcribe(audio_file : Protocol::FileSource, **options, &block : TranscriptionChunk ->) : Transcription
      transcribe(audio_file, **options, on_chunk: block)
    end

    # :nodoc:
    def inspect_attributes
      {text: text, model: model, language: language, duration: duration}
    end
  end
end
