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
require "./crystal_llm/tools/provider_tools"
require "./crystal_llm/forward_declarations"
require "./crystal_llm/protocol"
require "./crystal_llm/provider"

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

  # TODO(2.0 port): restore when their subjects are ported — the rest of
  # ruby_llm.rb's module-level entry points, each a one-line delegation:
  #
  #   context { |config| }   -> Context.new(config.dup), yielding the copy first
  #   workflow(name, id:, metadata:) { |workflow| } -> Workflow.new(...).run
  #   chat(...)              -> Chat.new(...)
  #   count_tokens(text, model:, provider:) -> chat(...).count_tokens(text)
  #   tokenize(...)          -> Tokenization.tokenize(...)
  #   batch(chats)           -> Batch.submit(chats)
  #   embed(...)             -> Embedding.embed(...)
  #   embed_later(text, model:, provider:, dimensions:) -> EmbeddingRequest.new(...)
  #   moderate(...)          -> Moderation.moderate(...)
  #   research(...) / research_later(...) -> ResearchJob
  #   paint(...)             -> Image.paint(...)
  #   animate(...) / animate_later(...) -> Video.animate / VideoJob.animate_later
  #   speak(...)             -> Speech.speak(...)
  #   transcribe(...)        -> Transcription.transcribe(...)
  #   ocr(...)               -> OCR.ocr(...)
  #   rerank(...)            -> Rerank.rerank(...)
  #   upload(...) / download(...) -> UploadedFile.upload / UploadedFile.download
  #   cache(...)             -> CachedContent.create(...)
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
