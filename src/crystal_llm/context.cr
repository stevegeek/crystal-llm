# ported from lib/ruby_llm/context.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A Context is an isolated configuration scope. It offers the same entry
  # points as the top-level CrystalLLM module but reads from its own
  # Configuration copy instead of the global one, which suits multi-tenant
  # applications and per-request overrides.
  #
  # Contexts are created with `CrystalLLM.context`:
  #
  #     ctx = CrystalLLM.context do |config|
  #       config.openai_api_key = ENV["TENANT_OPENAI_API_KEY"]
  #       config.request_timeout = 180
  #     end
  #
  #     ctx.chat.ask "Explain Crystal blocks."
  #     ctx.paint("A paper boat in the rain").save("boat.png")
  #     ctx.transcribe("meeting.wav").text
  #
  # The global configuration is left untouched.
  #
  # Batch submission uses each chat's own configuration (a chat carries the
  # config it was built with), so there is no context entry point for it. To
  # look up an existing batch, where no chats carry the config, pass a
  # context to `Batch.find`:
  #
  #     CrystalLLM::Batch.find(id, provider: :anthropic, context: ctx)
  class Context
    # :nodoc:
    getter config : Configuration

    # :nodoc:
    def initialize(@config : Configuration)
    end

    # Connects to an MCP server using this context's configuration, so its
    # proxy, TLS options, and timeouts apply to the server's requests.
    # Accepts the same arguments as `CrystalLLM.mcp`.
    def mcp(**options) : MCP
      MCP.define(**options).new(context: self)
    end

    # Creates a new Chat that uses this context's configuration. Accepts the
    # same arguments as `CrystalLLM.chat`.
    def chat(**options) : Chat
      Chat.new(**options, context: self)
    end

    # Judges text, structured data, or images using this context's
    # configuration. Accepts the same arguments as `CrystalLLM.judge`.
    def judge(input = nil, **options) : Judgment
      Judge.judge(input, **options, context: self)
    end

    # :ditto:
    def judge(input = nil, **options, &) : Judgment
      Judge.judge(input, **options, context: self) { |data| with data yield data }
    end

    # Counts tokens using this context's configuration. Accepts the same
    # arguments as `CrystalLLM.count_tokens`.
    def count_tokens(text : String, *, model : String? = nil, provider : String | Symbol | Nil = nil) : Int64
      chat(model: model, provider: provider).count_tokens(text)
    end

    # Tokenizes plain text using this context's configuration. Accepts the
    # same arguments as `CrystalLLM.tokenize`.
    def tokenize(text : String, **options) : Tokenization
      Tokenization.tokenize(text, **options, context: self)
    end

    # Runs a named workflow using this context's instrumenter. Accepts the
    # same arguments as `CrystalLLM.workflow`.
    def workflow(name, *, id = nil, metadata = nil, &block : Workflow -> T) : T forall T
      Workflow.new(name, id: id, metadata: metadata, config: config).run(&block)
    end

    # Generates embeddings using this context's configuration. Accepts the
    # same arguments as `CrystalLLM.embed`.
    def embed(text : String | Array(String) | Nil, **options) : Embedding
      Embedding.embed(text, **options, context: self)
    end

    # Stages an embedding request using this context's configuration.
    # Accepts the same arguments as `CrystalLLM.embed_later`.
    def embed_later(text : String | Array(String), *, model : String? = nil,
                    provider : String | Symbol | Nil = nil, dimensions : Int32? = nil) : EmbeddingRequest
      EmbeddingRequest.new(text, model: model, provider: provider, dimensions: dimensions, context: self)
    end

    # Generates an image using this context's configuration. Accepts the
    # same arguments as `CrystalLLM.paint`.
    def paint(prompt : String, **options)
      Image.paint(prompt, **options, context: self)
    end

    # Generates a video using this context's configuration, blocking until
    # it is ready. Accepts the same arguments as `CrystalLLM.animate`.
    def animate(prompt : String? = nil, **options) : Video
      Video.animate(prompt, **options, context: self)
    end

    # Submits a video generation job using this context's configuration.
    # Accepts the same arguments as `CrystalLLM.animate_later`.
    def animate_later(prompt : String? = nil, **options) : VideoJob
      VideoJob.animate_later(prompt, **options, context: self)
    end

    # Runs content moderation using this context's configuration. Accepts
    # the same arguments as `CrystalLLM.moderate`.
    def moderate(input : String | Array(String) | Nil = nil, **options) : Moderation
      Moderation.moderate(input, **options, context: self)
    end

    # Runs hosted research using this context's configuration. Accepts the
    # same arguments as `CrystalLLM.research`.
    def research(prompt : String, **options) : Message
      ResearchJob.research(prompt, **options, context: self)
    end

    # Submits hosted research using this context's configuration. Accepts
    # the same arguments as `CrystalLLM.research_later`.
    def research_later(prompt : String, **options) : ResearchJob
      ResearchJob.research_later(prompt, **options, context: self)
    end

    # Generates speech audio using this context's configuration. Given a
    # block, yields SpeechChunk objects and returns the complete Speech.
    # Accepts the same arguments as `CrystalLLM.speak`.
    def speak(input : String, **options) : Speech
      Speech.speak(input, **options, context: self)
    end

    # :ditto:
    def speak(input : String, **options, &block : SpeechChunk ->) : Speech
      Speech.speak(input, **options, context: self, on_chunk: block)
    end

    # Generates music or a sound effect using this context's configuration.
    # Given a block, yields CompositionChunk objects and returns the complete
    # Composition. Accepts the same arguments as `CrystalLLM.compose`.
    def compose(prompt : String, **options) : Composition
      Composition.compose(prompt, **options, context: self)
    end

    # :ditto:
    def compose(prompt : String, **options, &block : CompositionChunk ->) : Composition
      Composition.compose(prompt, **options, context: self, on_chunk: block)
    end

    # Transcribes audio using this context's configuration. Accepts the same
    # arguments as `CrystalLLM.transcribe`.
    def transcribe(audio_file : Protocol::FileSource, **options) : Transcription
      Transcription.transcribe(audio_file, **options, context: self)
    end

    # :ditto:
    def transcribe(audio_file : Protocol::FileSource, **options, &block : TranscriptionChunk ->) : Transcription
      Transcription.transcribe(audio_file, **options, context: self, on_chunk: block)
    end

    # Extracts document text using this context's configuration. Accepts
    # the same arguments as `CrystalLLM.ocr`.
    def ocr(file : Protocol::FileSource, **options) : OCR
      OCR.ocr(file, **options, context: self)
    end

    # Ranks documents using this context's configuration. Accepts the same
    # arguments as `CrystalLLM.rerank`.
    def rerank(query : String, documents : Array(String), **options) : Rerank
      Rerank.rerank(query, documents, **options, context: self)
    end

    # Searches the web using this context's configuration. Accepts the same
    # arguments as `CrystalLLM.search`.
    def search(query : String, **options) : WebSearch
      WebSearch.search(query, **options, context: self)
    end

    # Reads a web page using this context's configuration. Accepts the same
    # arguments as `CrystalLLM.fetch`.
    def fetch(url : String | URI, **options) : WebPage
      WebPage.fetch(url, **options, context: self)
    end

    # Uploads a file to a provider using this context's configuration.
    # Accepts the same arguments as `CrystalLLM.upload`.
    def upload(file : Protocol::FileSource, **options) : UploadedFile
      UploadedFile.upload(file, **options, context: self)
    end

    # Downloads a provider-hosted file using this context's configuration.
    # Accepts the same arguments as `CrystalLLM.download`.
    def download(id : String, **options) : DownloadedFile
      UploadedFile.download(id, **options, context: self)
    end

    # Creates a provider-side prompt cache using this context's
    # configuration. Accepts the same arguments as `CrystalLLM.cache`.
    def cache(content : String?, **options) : CachedContent
      CachedContent.create(content, **options, context: self)
    end
  end
end
