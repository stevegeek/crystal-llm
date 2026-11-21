# ported from lib/ruby_llm.rb @ ruby_llm 2.2.3
#
# CrystalLLM — a delightful Crystal interface to modern AI language models.
#
# A faithful port of ruby_llm (crmne/ruby_llm). The public API mirrors the gem;
# see PORTING.md for the porting conventions.
#
# TODO(2.0 port): this file requires ONLY the sources already ported to
# ruby_llm 2.2.3. Sources still at 1.16.0 stay on disk, unrequired, until they
# are ported; add each back here when it is.
require "./crystal_llm/version"
require "./crystal_llm/error"
require "./crystal_llm/support/fiber_local"
require "./crystal_llm/support/json_value"
require "./crystal_llm/support/cancellation"
require "./crystal_llm/support/deprecated_enumerable"
require "./crystal_llm/support/deprecated_job_predicates"
require "./crystal_llm/support/deprecator"
require "./crystal_llm/support/inspectable"
require "./crystal_llm/support/instrumentation"
require "./crystal_llm/support/process_cache"
require "./crystal_llm/support/progress_reporter"
require "./crystal_llm/support/utils"
require "./crystal_llm/files/mime_type"
require "./crystal_llm/files/saving"
require "./crystal_llm/configuration"
require "./crystal_llm/tokens"
require "./crystal_llm/cost"
require "./crystal_llm/model"
require "./crystal_llm/models"
require "./crystal_llm/accounting/usage"
require "./crystal_llm/transport/ssl_options"
require "./crystal_llm/transport/multipart"
require "./crystal_llm/transport/env"
require "./crystal_llm/transport/middleware"
require "./crystal_llm/transport/adapter"
require "./crystal_llm/transport/log_formatter"
require "./crystal_llm/transport/release_request"
require "./crystal_llm/transport/json_response"
require "./crystal_llm/transport/error_middleware"
require "./crystal_llm/transport/signing_middleware"
require "./crystal_llm/transport/usage_middleware"
require "./crystal_llm/transport/connection"
require "./crystal_llm/transport/event_stream_parser"
require "./crystal_llm/transport/websocket_connection"
require "./crystal_llm/thinking"
require "./crystal_llm/citation"
require "./crystal_llm/choice"
require "./crystal_llm/probability"
require "./crystal_llm/content_filter"
require "./crystal_llm/web_source"
require "./crystal_llm/progress"
require "./crystal_llm/tool_call"
require "./crystal_llm/server_tool_call"
require "./crystal_llm/search_results"
require "./crystal_llm/uploaded_file"
require "./crystal_llm/downloaded_file"
require "./crystal_llm/stored_file"
require "./crystal_llm/attachment"
require "./crystal_llm/message"
require "./crystal_llm/chunk"
require "./crystal_llm/queued_message"
require "./crystal_llm/request_shape"
require "./crystal_llm/schema"
require "./crystal_llm/support/rescuable"
require "./crystal_llm/question"
require "./crystal_llm/input_required_error"
require "./crystal_llm/tool"
require "./crystal_llm/tools/provider_tools"
require "./crystal_llm/tools/search"
require "./crystal_llm/forward_declarations"
require "./crystal_llm/protocol"
require "./crystal_llm/provider"
require "./crystal_llm/accounting/operation"
require "./crystal_llm/fallback"
require "./crystal_llm/chat/tool_call_ids"
require "./crystal_llm/chat/tool_call_state"
require "./crystal_llm/chat/tool_concurrency"
require "./crystal_llm/chat/tool_search"
require "./crystal_llm/chat/tool_sequences"
require "./crystal_llm/embedding"
require "./crystal_llm/embedding_request"
require "./crystal_llm/moderation"
require "./crystal_llm/image"
require "./crystal_llm/video"
require "./crystal_llm/video_job"
require "./crystal_llm/speech"
require "./crystal_llm/speech_chunk"
require "./crystal_llm/transcription"
require "./crystal_llm/transcription/segment"
require "./crystal_llm/transcription/wav_audio"
require "./crystal_llm/transcription_chunk"
require "./crystal_llm/ocr"
require "./crystal_llm/rerank"
require "./crystal_llm/tokenization"
require "./crystal_llm/cached_content"
require "./crystal_llm/research_job"
require "./crystal_llm/score"
require "./crystal_llm/judgment"
require "./crystal_llm/batch"
require "./crystal_llm/protocols/chat_completions"
require "./crystal_llm/protocols/files"
require "./crystal_llm/protocols/openai/batches"
require "./crystal_llm/protocols/openai/files"
require "./crystal_llm/protocols/responses"
require "./crystal_llm/protocols/openai/decisions"
require "./crystal_llm/providers/openai"

module CrystalLLM
  @@config : Configuration? = nil
  @@logger : ::Log? = nil
  @@deprecator : Support::Deprecator? = nil

  # :nodoc:
  def self.deprecator : Support::Deprecator
    @@deprecator ||= Support::Deprecator.new
  end

  # Emits the instrumentation event *name* around the block and returns the
  # block's value. See `Support::Instrumentation.instrument`.
  #
  # :nodoc:
  def self.instrument(name : String, payload : Support::Instrumentation::Payload? = nil, *,
                      config : Configuration? = nil, **attributes,
                      &block : Support::Instrumentation::Payload -> T) : T forall T
    Support::Instrumentation.instrument(name, payload, **attributes, config: config, &block)
  end

  # :nodoc:
  def self.instrument(name : String, payload : Support::Instrumentation::Payload? = nil, *,
                      config : Configuration? = nil, **attributes) : Nil
    Support::Instrumentation.instrument(name, payload, **attributes, config: config)
  end

  # Attributes the usage of every operation run inside the block to *owner*,
  # a record of your application that includes `Accounting::Usage::Owner`.
  def self.with_owner(owner : Accounting::Usage::Owner?, &)
    Accounting::Usage.with_owner(owner) { yield }
  end

  # :nodoc:
  def self.with_usage_owner(owner : Accounting::Usage::Owner?, &)
    deprecator.deprecate("CrystalLLM.with_usage_owner", replacement: "CrystalLLM.with_owner", removal: "3.0")
    with_owner(owner) { yield }
  end

  # Returns the Models registry, used to browse, find, and refresh model
  # metadata.
  #
  #     CrystalLLM.models.find("claude-haiku-4-5")
  #     CrystalLLM.models.refresh
  def self.models : Models
    Models.instance
  end

  # Yields the global configuration for block-style setup. Call this once at
  # startup to set API keys and defaults.
  #
  #     CrystalLLM.configure do |config|
  #       config.openai_api_key = ENV["OPENAI_API_KEY"]?
  #     end
  def self.configure(&) : Nil
    yield config
  end

  # Returns the global Configuration instance.
  def self.config : Configuration
    @@config ||= Configuration.new
  end

  # The configured logger, or one built from `Configuration#log_file` and
  # `Configuration#log_level`.
  #
  # :nodoc:
  def self.logger : ::Log
    config.logger || (@@logger ||= build_logger)
  end

  private def self.build_logger : ::Log
    destination = config.log_file
    io = destination.is_a?(String) ? File.open(destination, "a") : destination
    backend = ::Log::IOBackend.new(io, dispatcher: ::Log::DispatchMode::Sync)
    ::Log.new("CrystalLLM", backend, config.log_level)
  end

  # Tokenizes plain text and returns a Tokenization with its token IDs
  # and count. Excludes chat formatting and billable generation usage.
  # See `Tokenization.tokenize` for options.
  def self.tokenize(text : String, **options) : Tokenization
    Tokenization.tokenize(text, **options)
  end

  # Submits requests staged with `Chat#ask_later` or `.embed_later` as a
  # provider-side batch and returns a Batch. A batch takes chats or
  # embedding requests, not both. Look up an existing batch with
  # `Batch.find`.
  #
  #     chats = documents.map do |doc|
  #       CrystalLLM.chat(model: "claude-haiku-4-5").ask_later(doc.text)
  #     end
  #     batch = CrystalLLM.batch(chats)
  def self.batch(chats) : Batch
    Batch.submit(chats)
  end

  # Generates a vector embedding for a text, or one embedding per element
  # when given an array of strings. Returns an Embedding. Arguments are
  # forwarded to `Embedding.embed`.
  #
  #     embedding = CrystalLLM.embed("Crystal is a programmer's best friend")
  #     embedding.vector # => [0.018, -0.027, ...]
  def self.embed(text : String | Array(String) | Nil, **options) : Embedding
    Embedding.embed(text, **options)
  end

  # Stages a text for embedding without contacting the provider, and
  # returns an EmbeddingRequest. Submit an array of staged requests as a
  # provider-side batch with `.batch`; once the batch completes, each
  # request's `EmbeddingRequest#result` holds its Embedding.
  #
  #     requests = texts.map { |text| CrystalLLM.embed_later(text) }
  #     batch = CrystalLLM.batch(requests)
  def self.embed_later(text : String | Array(String), *, model : String? = nil,
                       provider : String | Symbol | Nil = nil, dimensions : Int32? = nil) : EmbeddingRequest
    EmbeddingRequest.new(text, model: model, provider: provider, dimensions: dimensions)
  end

  # Checks text or image attachments against the provider's moderation
  # model and returns a Moderation result. Arguments are forwarded to
  # `Moderation.moderate`. An explicitly selected provider can use a
  # configured moderation resource without a model.
  #
  #     result = CrystalLLM.moderate("Some user input text")
  #     result.flagged? # => false
  def self.moderate(input : String | Array(String) | Nil = nil, **options) : Moderation
    Moderation.moderate(input, **options)
  end

  # Runs a hosted research task and returns its report as a Message.
  # Requires explicit `provider:` and `agent:`. See `ResearchJob.research`.
  def self.research(prompt : String, **options) : Message
    ResearchJob.research(prompt, **options)
  end

  # Submits a hosted research task and returns a ResearchJob immediately.
  # Requires explicit `provider:` and `agent:`. See
  # `ResearchJob.research_later`.
  def self.research_later(prompt : String, **options) : ResearchJob
    ResearchJob.research_later(prompt, **options)
  end

  # Generates or edits an image and returns an Image, or an array of them
  # when `count:` is given. Pass `with:` for source images, `mask:` for a
  # mask, and `count:` for multiple results. See `Image.paint`.
  #
  #     image = CrystalLLM.paint("a sunset over mountains in watercolor style")
  #     image.save("sunset.png")
  def self.paint(prompt : String, **options)
    Image.paint(prompt, **options)
  end

  # Generates a video from a text prompt, blocks until the provider
  # finishes rendering it, and returns a Video. Arguments are forwarded
  # to `Video.animate`.
  #
  #     video = CrystalLLM.animate("a paper boat sailing down a rainy gutter")
  #     video.save("boat.mp4")
  def self.animate(prompt : String? = nil, **options) : Video
    Video.animate(prompt, **options)
  end

  # Submits a video generation job and returns a VideoJob immediately,
  # without waiting for the result. Arguments are forwarded to
  # `VideoJob.animate_later`.
  #
  #     job = CrystalLLM.animate_later("a paper boat sailing down a gutter")
  #     job.wait
  #     job.video.try &.save("boat.mp4")
  def self.animate_later(prompt : String? = nil, **options) : VideoJob
    VideoJob.animate_later(prompt, **options)
  end

  # Synthesizes speech from text and returns a Speech. Given a block,
  # yields SpeechChunk objects as audio arrives. Arguments are
  # forwarded to `Speech.speak`.
  #
  #     speech = CrystalLLM.speak "Hello, welcome to CrystalLLM!"
  #     speech.save("welcome.mp3")
  def self.speak(input : String, **options) : Speech
    Speech.speak(input, **options)
  end

  # :ditto:
  def self.speak(input : String, **options, &block : SpeechChunk ->) : Speech
    Speech.speak(input, **options, on_chunk: block)
  end

  # Transcribes an audio file and returns a Transcription. Arguments are
  # forwarded to `Transcription.transcribe`. Given a block, the transcript
  # streams as TranscriptionChunk objects.
  #
  #     transcription = CrystalLLM.transcribe("meeting.wav")
  #     transcription.text
  #
  #     CrystalLLM.transcribe("meeting.wav", model: "gpt-4o-transcribe") do |chunk|
  #       print chunk.delta
  #     end
  def self.transcribe(audio_file : Protocol::FileSource, **options) : Transcription
    Transcription.transcribe(audio_file, **options)
  end

  # :ditto:
  def self.transcribe(audio_file : Protocol::FileSource, **options, &block : TranscriptionChunk ->) : Transcription
    Transcription.transcribe(audio_file, **options, on_chunk: block)
  end

  # Extracts the text of a document or image and returns an OCR result.
  # Arguments are forwarded to `OCR.ocr`.
  #
  #     ocr = CrystalLLM.ocr("contract.pdf")
  #     ocr.markdown
  def self.ocr(file : Protocol::FileSource, **options) : OCR
    OCR.ocr(file, **options)
  end

  # Ranks documents by relevance to a query on providers with a rerank
  # endpoint. Arguments are forwarded to `Rerank.rerank`.
  #
  #     rerank = CrystalLLM.rerank("what is crystal", docs,
  #       model: "voyageai/rerank-2.5-lite", provider: :openrouter)
  #     rerank.results.first.document
  def self.rerank(query : String, documents : Array(String), **options) : Rerank
    Rerank.rerank(query, documents, **options)
  end

  # Uploads a file to a provider and returns an UploadedFile that can be
  # reused across chats. Arguments are forwarded to `UploadedFile.upload`.
  #
  #     file = CrystalLLM.upload("document.pdf", provider: :anthropic)
  #     chat.ask "Summarize this document", with: file
  def self.upload(file : Protocol::FileSource, **options) : UploadedFile
    UploadedFile.upload(file, **options)
  end

  # Downloads a provider file and returns a DownloadedFile. Save it with
  # `DownloadedFile#save` or read its bytes with `DownloadedFile#to_blob`.
  # Arguments are forwarded to `UploadedFile.download`.
  #
  #     CrystalLLM.download(file.id, provider: :openai).save("report.pdf")
  def self.download(id : String, **options) : DownloadedFile
    UploadedFile.download(id, **options)
  end

  # Creates a provider-side prompt cache and returns a CachedContent
  # that chats can attach with `Chat#with_caching`. Arguments are
  # forwarded to `CachedContent.create`.
  #
  #     cache = CrystalLLM.cache(big_document, model: "gemini-3.7-flash", ttl: 3600)
  #     chat = CrystalLLM.chat(model: "gemini-3.7-flash").with_caching(id: cache)
  def self.cache(content : String?, **options) : CachedContent
    CachedContent.create(content, **options)
  end

  # TODO(2.0 port): restore when their subjects are ported — the rest of
  # ruby_llm.rb's module-level entry points, each a one-line delegation:
  #
  #   context { |config| }   -> Context.new(config.dup), yielding the copy first
  #   workflow(name, id:, metadata:) { |workflow| } -> Workflow.new(...).run
  #   chat(...)              -> Chat.new(...)
  #   count_tokens(text, model:, provider:) -> chat(...).count_tokens(text)
  #   render_prompt(name, **locals) -> Prompt.render(name, **locals)
  #   mcp(...)               -> MCP.define(...).new
  #   judge(...)             -> Judge.judge(...)
  #   sandbox                -> Sandbox.resolve(config.sandbox, backend: config.sandbox_backend)
  #   providers              -> Provider.providers.values
  #
  # and the provider registrations (`Provider.register :openai, Providers::OpenAI`,
  # ...), which each provider file performs when it is required. The 1.16.0
  # versions of chat/models/providers/context live in the unrequired
  # `crystal_llm/facade.cr` and `crystal_llm/provider_media.cr`.
end
