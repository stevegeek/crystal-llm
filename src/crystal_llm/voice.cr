# ported from lib/ruby_llm/voice.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A Voice is a custom voice stored with a provider. Create one from a
  # recording of the speaker with `Voice.create`, then pass it to
  # `CrystalLLM.speak` with `voice:` the way you pass a built-in voice name.
  #
  #     voice = CrystalLLM::Voice.create(name: "Narrator", sample: "narrator.wav", provider: :elevenlabs)
  #     CrystalLLM.speak "Chapter one.", voice: voice, model: "eleven_multilingual_v2"
  #
  # Voice ids are provider-owned. Persist `#provider` alongside `#id` and pass
  # the id back as `voice:`, or to `Voice.find` and `Voice.delete`, later.
  #
  # Divergence: the instance method that deletes the voice raises
  # `CrystalLLM::Error` for a Voice built by hand without a provider, where
  # ruby_llm fails with NoMethodError.
  class Voice
    include Support::Inspectable

    # The provider-assigned voice identifier, which `CrystalLLM.speak` accepts
    # as `voice:`.
    getter id : String

    # The slug of the provider that stores the voice.
    getter provider : String?

    # The name the voice was created with.
    getter name : String?

    # The Time the provider created the voice, when it reports one.
    getter created_at : Time?

    # The Time the provider will delete the voice, or nil if it does not
    # expire.
    getter expires_at : Time?

    # The raw provider response data for the voice.
    getter metadata : Hash(String, JSON::Any)

    @provider_instance : Provider?

    # :nodoc:
    def initialize(*, @id : String, @provider_instance : Provider? = nil, provider : String | Symbol | Nil = nil,
                   @name : String? = nil, @created_at : Time? = nil, @expires_at : Time? = nil,
                   metadata : Hash(String, JSON::Any)? = nil)
      @provider = provider.try(&.to_s) || @provider_instance.try(&.slug)
      @metadata = metadata || {} of String => JSON::Any
    end

    # Returns the voice id, so a Voice works wherever a voice name does.
    def to_s(io : IO) : Nil
      io << id
    end

    # Deletes the voice from the provider and returns self.
    def delete : self
      provider = @provider_instance || raise Error.new("Voice #{id} was built without a provider")
      provider.delete_voice(id)
      self
    end

    # Creates a custom voice from *sample*, a recording of the speaker, and
    # returns a Voice. *sample* and *consent* may be a path, a URL, an IO, or
    # an Attachment. When *provider* is omitted, the provider of
    # `config.default_speech_model` is used.
    #
    #     CrystalLLM::Voice.create(name: "Narrator", sample: "narrator.wav", provider: :mistral)
    #
    # Gemini and OpenAI require *consent*, a recording of the same speaker
    # reading the provider's consent statement, and verify that it matches the
    # sample. OpenAI also needs *language*, the language the consent statement
    # is read in. *language* is the speaker's language on xAI and Mistral.
    # Providers that cannot carry *consent* or *language* raise ArgumentError.
    # *provider_options* carries the rest in the provider's own vocabulary and
    # is merged into the request as given.
    def self.create(*, name : String, sample : Protocol::FileSource, consent : Protocol::FileSource? = nil,
                    language : String? = nil, provider : String | Symbol | Nil = nil, context : Context? = nil,
                    provider_options = nil) : Voice
      provider_for(provider, context).create_voice(sample, name: name, consent: consent, language: language,
        provider_options: Accounting::Fields.hash(provider_options))
    end

    # Fetches the custom voice *id* and returns a Voice. When *provider* is
    # omitted, the provider of `config.default_speech_model` is used.
    #
    #     voice = CrystalLLM::Voice.find("c38kUX8pkfYO2kHyqfFy", provider: :elevenlabs)
    def self.find(id : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil) : Voice
      provider_for(provider, context).find_voice(id)
    end

    # Returns the custom voices created on the provider account. Built-in
    # voices are not included. When *provider* is omitted, the provider of
    # `config.default_speech_model` is used.
    #
    #     CrystalLLM::Voice.all(provider: :xai).map(&.name)
    def self.all(*, provider : String | Symbol | Nil = nil, context : Context? = nil) : Array(Voice)
      provider_for(provider, context).list_voices
    end

    # Deletes the custom voice *id* from the provider and returns nil.
    #
    #     CrystalLLM::Voice.delete(user.voice_id, provider: :elevenlabs)
    def self.delete(id : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil) : Nil
      provider_for(provider, context).delete_voice(id)
    end

    private def self.provider_for(provider : String | Symbol | Nil, context : Context?) : Provider
      config = context.try(&.config) || CrystalLLM.config
      return Provider.resolve!(provider).new(config) if provider

      Models.resolve(config.default_speech_model, config: config).last
    end

    # :nodoc:
    def inspect_attributes
      {id: id, provider: provider, name: name}
    end
  end
end
