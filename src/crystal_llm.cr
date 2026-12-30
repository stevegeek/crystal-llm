# ported from lib/ruby_llm.rb @ ruby_llm 2.3.0
#
# CrystalLLM — a delightful Crystal interface to modern AI language models.
#
# A faithful port of ruby_llm (crmne/ruby_llm). The public API mirrors the gem;
# see PORTING.md for the porting conventions.
#
# Requires the shard's sources, dependencies first; a newly
# ported file is added here. `crystal_llm/test_helper` and
# `crystal_llm/evaluation/spec` are left out: an application requires them
# from its spec helper.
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
require "./crystal_llm/support/partial_json"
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
require "./crystal_llm/accounting/billed_requests"
require "./crystal_llm/transport/ssl_options"
require "./crystal_llm/transport/multipart"
require "./crystal_llm/transport/env"
require "./crystal_llm/transport/middleware"
require "./crystal_llm/transport/adapter"
require "./crystal_llm/transport/proxy"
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
require "./crystal_llm/tools/wait"
require "./crystal_llm/task"
require "./crystal_llm/mcp"
require "./crystal_llm/file_store"
require "./crystal_llm/protocol"
require "./crystal_llm/provider"
require "./crystal_llm/provider/local_agent"
require "./crystal_llm/accounting/operation"
require "./crystal_llm/fallback"
require "./crystal_llm/chat/tool_call_ids"
require "./crystal_llm/chat/tool_call_state"
require "./crystal_llm/chat/tool_concurrency"
require "./crystal_llm/skill"
require "./crystal_llm/chat/tool_search"
require "./crystal_llm/chat/tool_sequences"
require "./crystal_llm/chat"
require "./crystal_llm/chat/typed_schema"
require "./crystal_llm/context"
require "./crystal_llm/workflow"
require "./crystal_llm/prompt"
require "./crystal_llm/embedding"
require "./crystal_llm/embedding_request"
require "./crystal_llm/moderation"
require "./crystal_llm/image"
require "./crystal_llm/video"
require "./crystal_llm/video_job"
require "./crystal_llm/voice"
require "./crystal_llm/speech"
require "./crystal_llm/speech_chunk"
require "./crystal_llm/composition"
require "./crystal_llm/composition_chunk"
require "./crystal_llm/transcription"
require "./crystal_llm/transcription/segment"
require "./crystal_llm/transcription/wav_audio"
require "./crystal_llm/transcription_chunk"
require "./crystal_llm/ocr"
require "./crystal_llm/rerank"
require "./crystal_llm/tokenization"
require "./crystal_llm/cached_content"
require "./crystal_llm/research_job"
require "./crystal_llm/vector_store"
require "./crystal_llm/web_page"
require "./crystal_llm/web_search"
require "./crystal_llm/refusal"
require "./crystal_llm/score"
require "./crystal_llm/judgment"
require "./crystal_llm/judge"
require "./crystal_llm/agent"
require "./crystal_llm/evaluation"
require "./crystal_llm/sandbox"
require "./crystal_llm/code_execution"
require "./crystal_llm/batch"
require "./crystal_llm/open_telemetry"
require "./crystal_llm/ui_stream"
require "./crystal_llm/protocols/chat_completions"
require "./crystal_llm/protocols/files"
require "./crystal_llm/protocols/openai/batches"
require "./crystal_llm/protocols/openai/files"
require "./crystal_llm/protocols/responses"
require "./crystal_llm/protocols/openai/decisions"
require "./crystal_llm/providers/openai"
require "./crystal_llm/protocols/anthropic"
require "./crystal_llm/providers/anthropic"
require "./crystal_llm/protocols/gemini"
require "./crystal_llm/protocols/interactions"
require "./crystal_llm/providers/gemini"
require "./crystal_llm/providers/mistral"
require "./crystal_llm/providers/vertexai"
require "./crystal_llm/providers/azure"
require "./crystal_llm/providers/openrouter"
require "./crystal_llm/providers/xai"
require "./crystal_llm/providers/cohere"
require "./crystal_llm/providers/deepgram"
require "./crystal_llm/providers/elevenlabs"
require "./crystal_llm/protocols/system_one"
require "./crystal_llm/providers/typesafe"
require "./crystal_llm/providers/hetzner"
require "./crystal_llm/providers/ollama"
require "./crystal_llm/providers/ollama_cloud"
require "./crystal_llm/providers/deepseek"
require "./crystal_llm/providers/gpustack"
require "./crystal_llm/providers/meta"
require "./crystal_llm/providers/moonshot"
require "./crystal_llm/providers/zai"
require "./crystal_llm/providers/perplexity"
require "./crystal_llm/providers/minimax"
require "./crystal_llm/protocols/converse"
require "./crystal_llm/protocols/invoke_model"
require "./crystal_llm/protocols/bedrock/files"
require "./crystal_llm/protocols/bedrock/guardrails"
require "./crystal_llm/protocols/bedrock/rerank"
require "./crystal_llm/protocols/bedrock/async_videos"
require "./crystal_llm/providers/bedrock"
require "./crystal_llm/protocols/acp"
require "./crystal_llm/protocols/copilot"
require "./crystal_llm/providers/antigravity"
require "./crystal_llm/providers/chatgpt"
require "./crystal_llm/providers/claude_code"
require "./crystal_llm/providers/codex"
require "./crystal_llm/providers/copilot"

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

  # Generates music or a sound effect from a prompt and returns a
  # Composition. Given a block, yields CompositionChunk objects as audio
  # arrives. Arguments are forwarded to `Composition.compose`.
  #
  #     song = CrystalLLM.compose "An upbeat surf rock instrumental"
  #     song.save("surf.mp3")
  def self.compose(prompt : String, **options) : Composition
    Composition.compose(prompt, **options)
  end

  # :ditto:
  def self.compose(prompt : String, **options, &block : CompositionChunk ->) : Composition
    Composition.compose(prompt, **options, on_chunk: block)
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

  # Judges text, structured data, or images against typed questions and
  # returns a Judgment. Accepts the same arguments as `Judge.judge`.
  # Subclass Judge to define reusable questions with probability, choice,
  # and score.
  #
  #     CrystalLLM.judge("Please help today",
  #       questions: {urgent: {type: :probability, instructions: "Is this urgent?"}})
  def self.judge(input = nil, **options) : Judgment
    Judge.judge(input, **options)
  end

  # :ditto:
  def self.judge(input = nil, **options, &) : Judgment
    Judge.judge(input, **options) { |data| with data yield data }
  end

  # Searches the web and returns a WebSearch with ranked results and no
  # generated answer. Arguments are forwarded to `WebSearch.search`.
  #
  #     search = CrystalLLM.search("Crystal 1.21 release notes", provider: :perplexity)
  #     search.results.first.url
  def self.search(query : String, **options) : WebSearch
    WebSearch.search(query, **options)
  end

  # Reads a web page through a provider and returns a WebPage with its text.
  # Arguments are forwarded to `WebPage.fetch`.
  #
  #     page = CrystalLLM.fetch("https://crystal-lang.org/blog/", provider: :deepseek)
  #     page.markdown
  def self.fetch(url : String | URI, **options) : WebPage
    WebPage.fetch(url, **options)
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

  # Returns a Context, an isolated set of configuration overrides.
  # Duplicates the global configuration and yields the copy if a block is
  # given. The context offers the same entry points as the top-level
  # CrystalLLM module (`Context#chat`, `Context#embed`, and so on) using its
  # own configuration.
  #
  #     context = CrystalLLM.context do |config|
  #       config.openai_api_key = "sk-customer-specific-key"
  #     end
  #     context.chat.ask "Hello"
  def self.context : Context
    Context.new(config.dup)
  end

  # :ditto:
  def self.context(& : Configuration ->) : Context
    context_config = config.dup
    yield context_config
    Context.new(context_config)
  end

  # Runs ordinary Crystal code as a named, instrumented workflow. Every
  # CrystalLLM event emitted inside the block includes the workflow ID and
  # name. Wrap meaningful regions with `Workflow#step` to add step
  # correlation.
  #
  #     CrystalLLM.workflow("Write article", id: "article-42") do |workflow|
  #       notes = workflow.step("Research") { researcher.ask(topic).content }
  #       workflow.step("Draft") { writer.ask(notes).content }
  #     end
  #
  # If *id* is omitted, CrystalLLM generates one. Pass *metadata* to attach
  # application data to every nested event as "workflow_metadata".
  # Workflows may nest; an inner workflow keeps its own identity and records
  # its parent as "workflow_parent_id". A usage ledger stores the workflow
  # and step of every attempt inside the block. The block's return value is
  # returned unchanged.
  def self.workflow(name, *, id = nil, metadata = nil, &block : Workflow -> T) : T forall T
    Workflow.new(name, id: id, metadata: metadata, config: config).run(&block)
  end

  # Creates a Chat conversation. Arguments are forwarded to `Chat.new`:
  # *model*, *provider*, *protocol*, *assume_model_exists*, and *context*.
  # With no arguments, uses the configured default model.
  #
  #     chat = CrystalLLM.chat
  #     chat.ask "What is the capital of France?"
  #
  #     chat = CrystalLLM.chat(model: "claude-sonnet-5")
  def self.chat(**options) : Chat
    Chat.new(**options)
  end

  # Counts the tokens *text* would consume as a single user message, without
  # requesting a completion. Builds a minimal Chat and delegates to
  # `Chat#count_tokens`.
  #
  #     CrystalLLM.count_tokens("What is the capital of France?", model: "claude-haiku-4-5")
  def self.count_tokens(text : String, *, model : String? = nil, provider : String | Symbol | Nil = nil) : Int64
    chat(model: model, provider: provider).count_tokens(text)
  end

  # Renders the ECR prompt template *name* and returns the result as a
  # String. The name resolves to a `.txt.ecr` file under the prompt roots
  # (`app/prompts` by default). Keyword arguments become locals in the
  # template. See `Prompt`.
  #
  #     instructions = CrystalLLM.render_prompt("support/instructions", product_name: "BillingHub")
  #     chat.with_instructions(instructions)
  #
  # Raises PromptNotFoundError if the template file does not exist.
  macro render_prompt(_prompt_name, **locals)
    ::CrystalLLM::Prompt.render({{ _prompt_name }}{% unless locals.empty? %}, {{ locals.double_splat }}{% end %})
  end

  # Returns the registered provider classes.
  #
  #     CrystalLLM.providers.map(&.slug)
  #     # => ["anthropic", "azure", "bedrock", ...]
  def self.providers : Array(Provider.class)
    Provider.providers.values
  end

  # Connects to a Model Context Protocol server without writing an MCP
  # class. Pass *url* for a Streamable HTTP server, *command* for a local
  # server that speaks over stdio, or *transport* and *name* for a server
  # reached any other way, as `MCP.transport` describes. Also accepts *name*,
  # *bearer_token*, *headers*, *env*, *directory*, *timeout*, *prefix*,
  # *input_requests*, *log_level*, *extensions*, which takes a name or a Hash
  # of names to the settings of `MCP.extension`, and *oauth*, which takes
  # true or the options of `MCP.oauth`.
  #
  #     docs = CrystalLLM.mcp(url: "https://learn.microsoft.com/api/mcp")
  #     files = CrystalLLM.mcp(command: ["npx", "-y", "@modelcontextprotocol/server-filesystem", "."])
  #     CrystalLLM.mcp(url: server.endpoint, prefix: "mcp_#{server.id}", oauth: {owner: server})
  #
  # Returns an MCP.
  def self.mcp(**options) : MCP
    MCP.define(**options).new
  end

  # Returns the sandbox set with `Configuration#sandbox`, or nil when none
  # is, built for `Configuration#sandbox_backend`. Code from a model runs
  # in it unless a call names another.
  #
  #     CrystalLLM.sandbox.try(&.supported?) # => true
  #
  # Raises ConfigurationError when the configured value is not a sandbox.
  def self.sandbox : Sandbox::Runner?
    Sandbox.resolve(config.sandbox, backend: config.sandbox_backend)
  end

  # The provider registrations (`Provider.register :openai, Providers::OpenAI`,
  # ...) are performed by each provider file when it is required.
end
