# ported from lib/ruby_llm/protocol.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"
require "./protocol/streaming"
require "./protocol/binary_streaming"
require "./protocol/request_shapes"
require "./protocol/request_shapes/analysis"
require "./protocol/native_content"
require "./protocol/unsupported_operations"
require "./protocol/code_tools"
require "./protocol/compositions"
require "./protocol/paused_turns"
require "./protocol/research_jobs"
require "./protocol/tool_namespaces"
require "./protocol/stream_accumulator"
require "./protocol/cache_lifetime"
require "./protocol/replayed_arguments"
require "./protocol/stored_uploads"

module CrystalLLM
  # A Protocol knows how to talk to a family of provider APIs: rendering
  # request payloads, parsing responses, streaming chunks, and naming the
  # endpoints involved. Its counterpart, Provider, knows where to talk and
  # who it is. The protocols that ship with the shard live under
  # `CrystalLLM::Protocols`.
  #
  # Subclass Protocol, or a shipped subclass such as
  # `CrystalLLM::Protocols::ChatCompletions`, to support a new wire format.
  # Each operation (chat, embeddings, moderation, image generation, video
  # generation, speech, transcription, OCR, reranking, token counting, and
  # model listing) is served by three kinds of seam method you override:
  #
  # - `render_*` serializes a request into the wire payload, such as
  #   `render_payload` for chat or `render_embedding_payload`.
  # - `*_url` names the endpoint, such as `completion_url` or
  #   `embedding_url`.
  # - `parse_*` turns the wire response back into CrystalLLM objects, such
  #   as `parse_completion_body` or `parse_embedding_response`.
  #
  # Override the seams for the operations you support; the rest raise
  # NotImplementedError, which the operation reports as
  # "<Provider> doesn't support <operation>". For example:
  #
  #     class ChatCompletions < CrystalLLM::Protocols::ChatCompletions
  #       def completion_url : String
  #         "v2/chat"
  #       end
  #     end
  #
  # A protocol instance is constructed by its Provider and borrows the
  # provider's Connection, so subclasses never build HTTP clients
  # themselves.
  #
  # Divergences from ruby_llm:
  # - Every seam is declared here with its full signature, and an override
  #   repeats it exactly. ruby_llm's overrides take whichever keywords they
  #   need and swallow the rest with `**`; Crystal has no such thing, so a
  #   seam always receives every keyword. See PORTING.md, "Providers and
  #   protocols", for the list.
  # - Payloads are `Hash(String, JSON::Any)` (`Payload`); `json(...)` builds
  #   one from keyword arguments.
  # - A streaming operation takes its block as `on_chunk:`, a Proc or nil,
  #   so one signature serves both the streamed and the plain call.
  #   `Provider` keeps the block forms.
  # - ruby_llm prepends `UnsupportedOperations` and `ToolNamespaces` over
  #   the operations. Here the operations call them inline; overriding an
  #   operation and calling `super` behaves the same.
  # - Whether a protocol supports batches is asked of the class with
  #   `batches?`, which is true when the class or a module it includes
  #   defines `create_batch` (ruby_llm: `public_method_defined?`).
  # - The file operations of `Protocols::Files` (`upload`, `find`,
  #   `download`, `list_uris`) and the research and batch operations are
  #   declared here too, raising, because Provider calls them on whichever
  #   protocol class is registered.
  # - Operations and options are named by Strings ("embed", "purpose").
  class Protocol
    include Streaming
    include BinaryStreaming
    include RequestShapes
    include NativeContent
    include CodeTools
    include Compositions
    include UnsupportedOperations
    include ToolNamespaces

    # A JSON request payload.
    alias Payload = Hash(String, JSON::Any)

    # A request body: a JSON payload, or a multipart form for an upload.
    alias Body = Payload | Transport::Multipart::Form

    # Extra HTTP headers of a request.
    alias Headers = Hash(String, String)

    # The tools of a request, by name.
    alias ToolSet = Hash(String, Tool)

    # The chat's caching policy: the options of `Chat#with_caching`, false
    # when caching is turned off, or nil when none was given.
    alias Caching = Hash(String, JSON::Any) | Bool | Nil

    # A `Chat#before_request` hook: it may change the payload it is given.
    alias BeforeRequest = Proc(Payload, Nil)

    # Receives every finished usage entry of a request.
    alias UsageRecorder = Proc(Accounting::Usage::Entry, Nil)

    # Receives what a long-running completion has produced so far.
    alias ProgressRecorder = Proc(Message, Nil)

    # Receives each Chunk of a streamed completion.
    alias ChunkHandler = Proc(Chunk, Nil)

    # Turns an attachment the protocol cannot send into one it can, or nil
    # to leave it.
    alias UnsupportedAttachmentHandler = Proc(Attachment, Attachment?)

    # What an embedding request embeds.
    alias EmbeddingInput = String | Array(String) | Nil

    # What a moderation request checks.
    alias ModerationInput = String | Array(String) | Nil

    # A file given to an operation.
    alias FileSource = Attachment | Attachment::Source

    # The timestamp granularities a transcription asks for: one ("word"), or
    # several where the provider takes them.
    alias Timestamps = String | Symbol | Array(String) | Array(Symbol) | Nil

    # The Provider this protocol talks through.
    getter provider : Provider

    # The provider's Configuration.
    getter config : Configuration

    # The provider's HTTP connection. Subclasses use it to reach their
    # endpoints.
    getter connection : Transport::Connection

    # The Model this instance targets, or nil for model-less operations
    # such as listing models.
    getter model : Model?

    @usage_tracker : Accounting::Usage::Tracker? = nil

    # A provider builds its protocols with `protocol_class.new(self, model)`,
    # so a subclass keeps this signature.
    def initialize(@provider : Provider, @model : Model? = nil)
      @config = provider.config
      @connection = provider.connection
    end

    # Builds a JSON payload from keyword arguments, converting every value
    # with `Support::JSONValue.any`:
    #
    #     json(model: model.id, stream: true, messages: rendered)
    #
    # nil values stay as JSON null; drop them with `compact`.
    def json(**fields) : Payload
      Support::JSONValue.object(**fields)
    end

    # Converts one Crystal value into a `JSON::Any`.
    def json_value(value) : JSON::Any
      Support::JSONValue.any(value)
    end

    # Ruby's `Hash#compact`: *payload* without its JSON null values.
    def compact(payload : Payload) : Payload
      Support::JSONValue.compact(payload)
    end

    # Returns whether this protocol class supports batch requests: whether
    # it, or a module it includes, defines `create_batch`.
    def self.batches? : Bool
      # `has_method?` would also answer for inherited methods, Protocol's own
      # `create_batch` included, so each type's own methods are searched.
      {% begin %}
        {% found = false %}
        {% for type in [@type.instance] + @type.instance.ancestors %}
          {% if type != ::CrystalLLM::Protocol && type.methods.any? { |method| method.name == "create_batch" } %}
            {% found = true %}
          {% end %}
        {% end %}
        {{ found }}
      {% end %}
    end

    # Returns the part of *message* that holds its answer, or nil. A
    # protocol that marks parts of a turn as intermediate overrides it.
    #
    # :nodoc:
    def self.parse_answer_text(message : Message) : String?
      nil
    end

    # Returns the pages hosted web searches used for *message*. A protocol
    # that reports them overrides it.
    #
    # :nodoc:
    def self.parse_web_sources(message : Message) : Array(WebSource)
      [] of WebSource
    end

    # ------------------------------------------------------------------
    # Seams. Each raises NotImplementedError until a subclass overrides it:
    # render_* serializes a request to wire form, *_url names an endpoint,
    # and parse_* reads a wire response back into CrystalLLM objects.
    # ------------------------------------------------------------------

    private def not_implemented(name : String) : NoReturn
      raise NotImplementedError.new("#{self.class} must implement ##{name}")
    end

    # Renders a chat request.
    def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                       stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                       thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                       tool_prefs : Payload? = nil) : Payload
      not_implemented("render_payload")
    end

    def completion_url : String
      not_implemented("completion_url")
    end

    # Reads a chat response body. *raw* is the response it came in, or the
    # body itself for a result read out of a batch.
    def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
      not_implemented("parse_completion_body")
    end

    # The endpoint a streamed chat request goes to.
    def stream_url : String
      not_implemented("stream_url")
    end

    # Builds the Chunk of one streamed event.
    def build_chunk(data : Hash(String, JSON::Any)) : Chunk
      not_implemented("build_chunk")
    end

    def render_tool_approval_response(tool_call : ToolCall, *, approved : Bool, note : String? = nil) : JSON::Any
      not_implemented("render_tool_approval_response")
    end

    def models_url : String
      not_implemented("models_url")
    end

    def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
      not_implemented("parse_list_models_response")
    end

    # *with* holds the attachments to embed beside the text, and is empty
    # unless `embedding_media?` is true.
    def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                 task_type : String? = nil, title : String? = nil,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Payload = Payload.new) : Payload
      not_implemented("render_embedding_payload")
    end

    def embedding_url(*, model : String?) : String
      not_implemented("embedding_url")
    end

    def parse_embedding_response(response : Transport::Response, *, model : String?,
                                 text : EmbeddingInput) : Embedding
      not_implemented("parse_embedding_response")
    end

    def render_moderation_payload(input : ModerationInput, *, model : String?,
                                  with attachments : Array(Attachment) = [] of Attachment,
                                  provider_options : Payload = Payload.new) : Payload
      not_implemented("render_moderation_payload")
    end

    def moderation_url : String
      not_implemented("moderation_url")
    end

    def parse_moderation_response(response : Transport::Response, *, model : String?) : Moderation
      not_implemented("parse_moderation_response")
    end

    # *with* is nil when no reference image was given.
    def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                             with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                             provider_options : Payload = Payload.new) : Body
      not_implemented("render_image_payload")
    end

    def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
      not_implemented("images_url")
    end

    def parse_image_response(response : Transport::Response, *, model : String?) : Image?
      not_implemented("parse_image_response")
    end

    def render_video_payload(prompt : String?, *, model : String?, with attachments : Array(Attachment) = [] of Attachment,
                             provider_options : Payload = Payload.new) : Body
      not_implemented("render_video_payload")
    end

    def video_url : String
      not_implemented("video_url")
    end

    # Reads the job a video request started. *duration* and *resolution* are
    # what the request asked for.
    def parse_video_job(response : Transport::Response, *, model : String?,
                        duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
      not_implemented("parse_video_job")
    end

    def video_job_url(job : VideoJob) : String
      not_implemented("video_job_url")
    end

    # Reads the state a poll of *job* reports.
    def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
      not_implemented("parse_video_job_status")
    end

    def download_video(job : VideoJob) : Video
      not_implemented("download_video")
    end

    def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                              provider_options : Payload = Payload.new) : Body
      not_implemented("render_speech_payload")
    end

    def speech_url(*, model : String?) : String
      not_implemented("speech_url")
    end

    def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                              format : String?) : Speech
      not_implemented("parse_speech_response")
    end

    def render_composition_payload(prompt : String, *, model : String?, duration : Float64? = nil,
                                   format : String? = nil,
                                   with attachments : Array(Attachment) = [] of Attachment,
                                   provider_options : Payload = Payload.new) : Payload
      not_implemented("render_composition_payload")
    end

    def composition_url(*, model : String?, duration : Float64? = nil, format : String? = nil) : String
      not_implemented("composition_url")
    end

    def parse_composition_response(response : Transport::Response, *, model : String?, duration : Float64?,
                                   format : String?) : Composition
      not_implemented("parse_composition_response")
    end

    def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                     language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                     speaker_names : Array(String)? = nil,
                                     speaker_references : Array(Attachment)? = nil,
                                     provider_options : Payload = Payload.new, prompt : String? = nil,
                                     temperature : Float64? = nil) : Body
      not_implemented("render_transcription_payload")
    end

    def transcription_url : String
      not_implemented("transcription_url")
    end

    def parse_transcription_response(response : Transport::Response, *, model : String?) : Transcription
      not_implemented("parse_transcription_response")
    end

    def render_ocr_payload(file : Attachment, *, model : String?, pages : Array(Int32)? = nil,
                           provider_options : Payload = Payload.new) : Body
      not_implemented("render_ocr_payload")
    end

    def ocr_url : String
      not_implemented("ocr_url")
    end

    def parse_ocr_response(response : Transport::Response, *, model : String?) : OCR
      not_implemented("parse_ocr_response")
    end

    def render_rerank_payload(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?,
                              top_n : Int32? = nil, provider_options : Payload = Payload.new) : Payload
      not_implemented("render_rerank_payload")
    end

    def rerank_url : String
      not_implemented("rerank_url")
    end

    def parse_rerank_response(response : Transport::Response, *, model : String?,
                              documents : CrystalLLM::Rerank::Documents = [] of String) : Rerank
      not_implemented("parse_rerank_response")
    end

    # *questions* maps each question's name to the resolved question.
    def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question),
                                model : String?,
                                with attachments : Array(Attachment) = [] of Attachment,
                                provider_options : Payload = Payload.new) : Payload
      not_implemented("render_judgment_payload")
    end

    def judgment_url : String
      not_implemented("judgment_url")
    end

    def parse_judgment_response(response : Transport::Response, *,
                                questions : Hash(String, Judge::Question)) : Judgment
      not_implemented("parse_judgment_response")
    end

    def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                    tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                    schema : Payload? = nil, citations : Bool = false,
                                    caching : Caching = nil) : Payload
      not_implemented("render_count_tokens_payload")
    end

    def count_tokens_url : String
      not_implemented("count_tokens_url")
    end

    def parse_count_tokens_response(response : Transport::Response) : Int64
      not_implemented("parse_count_tokens_response")
    end

    def render_tokenization_payload(text : String, *, model : String?) : Payload
      not_implemented("render_tokenization_payload")
    end

    def tokenization_url : String
      not_implemented("tokenization_url")
    end

    def parse_tokenization_response(response : Transport::Response, *, model : String?) : Tokenization
      not_implemented("parse_tokenization_response")
    end

    def render_compaction_payload(messages : Array(Message)) : Payload
      not_implemented("render_compaction_payload")
    end

    def compaction_url : String
      not_implemented("compaction_url")
    end

    def parse_compaction_response(response : Transport::Response) : Message
      not_implemented("parse_compaction_response")
    end

    def render_cache_payload(content : String?, *, model : String?, ttl : Message::CacheTTL? = nil,
                             instructions : String? = nil,
                             attachments : Array(Attachment) = [] of Attachment) : Payload
      not_implemented("render_cache_payload")
    end

    def render_cache_update_payload(*, ttl : Message::CacheTTL?) : Payload
      not_implemented("render_cache_update_payload")
    end

    def caches_url : String
      not_implemented("caches_url")
    end

    def cache_url(name : String) : String
      not_implemented("cache_url")
    end

    def parse_cache_response(data : JSON::Any) : CachedContent
      not_implemented("parse_cache_response")
    end

    # ------------------------------------------------------------------
    # Operations.
    # ------------------------------------------------------------------

    # Returns the options of *operation* ("upload", "paint", "transcribe",
    # "compose", "embed", "search", or "list") this wire format has no way to carry, as an Array of
    # names. CrystalLLM raises ArgumentError when a caller gives one, rather
    # than dropping it. The default is none.
    #
    #     def rejected_options(operation : String) : Array(String)
    #       operation == "paint" ? ["count"] : super
    #     end
    def rejected_options(operation : String) : Array(String)
      [] of String
    end

    # :nodoc:
    def reject_options(operation : String | Symbol, **options) : Nil
      given = [] of String
      options.each { |name, value| given << name.to_s unless value.nil? }
      rejected = rejected_options(operation.to_s) & given
      return if rejected.empty?

      raise ArgumentError.new("#{@provider.name} #{operation} does not accept #{rejected.join(", ")}")
    end

    def tool_approval_response(tool_call : ToolCall, *, approved : Bool, note : String? = nil) : Message
      unsupported_operation("tool_approval_response") do
        Message.new(role: "tool", content: approved ? "Approved" : note || "Denied", tool_call_id: tool_call.id,
          provider_call_id: tool_call.provider_call_id,
          raw_content: render_tool_approval_response(tool_call, approved: approved, note: note))
      end
    end

    # Runs a chat completion and returns the assistant's Message. With
    # *on_chunk* the response is streamed and each Chunk is handed to it.
    #
    # An override that only wraps the call can forward everything:
    #
    #     def complete(messages : Array(Message), **options) : Message
    #       super(messages, **options)
    #     end
    def complete(messages : Array(Message), *, tools : ToolSet, temperature : Float64?,
                 provider_options : Payload = Payload.new, headers : Headers = Headers.new,
                 schema : Payload? = nil, thinking : Thinking::Config? = nil, max_output_tokens : Int64? = nil,
                 citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil,
                 before_request : Array(BeforeRequest) = [] of BeforeRequest,
                 usage_recorder : UsageRecorder? = nil, progress_recorder : ProgressRecorder? = nil,
                 provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry) = [] of CrystalLLM::Tools::ProviderTools::Entry,
                 compaction : Payload? = nil, end_user : String? = nil,
                 on_chunk : ChunkHandler? = nil) : Message
      resolution = resolve_provider_tools_for_request(provider_tools)
      headers = merge_tool_headers(resolution.headers, headers) if resolution
      headers = apply_compaction_headers(headers, compaction) if compaction
      payload = render(
        messages, tools: tools, tool_prefs: tool_prefs, temperature: temperature,
        max_output_tokens: max_output_tokens, provider_options: provider_options, schema: schema,
        thinking: thinking, citations: citations, caching: caching, compaction: compaction, end_user: end_user,
        before_request: before_request, provider_tools: provider_tools, stream: !on_chunk.nil?
      )

      message = complete_request(payload, headers, usage_recorder: usage_recorder,
        progress_recorder: progress_recorder, on_chunk: on_chunk)
      route_native_tool_calls(restore_tool_namespaces(message, tools), tools)
    end

    # Sends a rendered chat *payload* and returns the Message.
    #
    # :nodoc:
    def complete_request(payload : Payload, headers : Headers, *, usage_recorder : UsageRecorder? = nil,
                         progress_recorder : ProgressRecorder? = nil, on_chunk : ChunkHandler? = nil) : Message
      # The caller's block can raise the error of another operation it ran.
      yielding = false
      begin
        track_usage("chat", on_finish: usage_recorder) do |tracker|
          if on_chunk
            stream_response(payload, headers) do |chunk|
              tracker.observe(chunk)
              yielding = true
              on_chunk.call(chunk)
              yielding = false
            end
          else
            sync_response(payload, headers)
          end
        end
      rescue error : Error
        raise error if yielding

        error = unsupported_parameter_error(error)
        claim_error(error, payload)
        raise error
      rescue error : NotImplementedError
        raise error if yielding

        raise Error.new("#{@provider.name} doesn't support chat")
      end
    end

    # Returns the request field a rejected request named as one the model
    # does not take, such as "temperature" or "reasoning.effort", or nil.
    # Protocols whose errors say so override it, and list in
    # `wire_parameters` the fields that carry CrystalLLM settings.
    #
    # A String is a request field. A Symbol names the setting itself, for an
    # error that names no field.
    def parse_unsupported_parameter(response : Transport::Response) : String | Symbol | Nil
      nil
    end

    # The request fields that carry CrystalLLM settings, mapped to the setting
    # `UnsupportedParameterError#parameter` names for them.
    def wire_parameters : Hash(String, String)
      {} of String => String
    end

    # Renders the payload of a chat request without sending it.
    def render(messages : Array(Message), *, tools : ToolSet, temperature : Float64?,
               provider_options : Payload = Payload.new, schema : Payload? = nil,
               thinking : Thinking::Config? = nil, max_output_tokens : Int64? = nil, citations : Bool = false,
               caching : Caching = nil, tool_prefs : Payload? = nil,
               before_request : Array(BeforeRequest) = [] of BeforeRequest, stream : Bool = false,
               provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry) = [] of CrystalLLM::Tools::ProviderTools::Entry,
               compaction : Payload? = nil, end_user : String? = nil) : Payload
      messages = flatten_messages(messages)
      tools = flatten_tools(tools)
      unsupported_operation("render") do
        payload = render_payload(
          messages,
          tools: tools,
          tool_prefs: tool_prefs,
          temperature: temperature,
          max_output_tokens: max_output_tokens,
          model: request_model,
          stream: stream,
          schema: schema,
          thinking: thinking,
          citations: citations,
          caching: caching
        )
        payload = apply_end_user(payload, end_user) if end_user
        payload = apply_compaction(payload, compaction) if compaction
        payload = Support::Utils.deep_merge(payload, provider_options)
        payload = apply_provider_tools(payload, provider_tools)
        payload = apply_tool_search(apply_code_tools(payload, tool_prefs.try(&.["code"]?)))
        apply_before_request_hooks(payload, before_request)
      end
    end

    # Returns whether the API searches deferred tools itself. Chat gives a
    # model on any other API a `tool_search` tool of its own instead.
    def tool_search? : Bool
      false
    end

    # Returns whether the API takes a call's result after the model went on,
    # so a `Tool.background` call runs while the model works.
    def background_tool_calls? : Bool
      false
    end

    # Returns whether the completion request carries *compaction*, the Hash
    # from `Chat#with_compaction`, so the API compacts the context itself with
    # every option given. Chat summarizes the conversation on its own side for
    # any other API.
    def server_compaction?(compaction : Payload) : Bool
      false
    end

    # Returns whether the API has an endpoint that compacts the context on
    # request, honouring every option in *compaction*. `Chat#compact`
    # summarizes on its own side for any other API.
    def manual_compaction?(compaction : Payload) : Bool
      false
    end

    # Returns *caching* for a fallback attempt, without the options this
    # wire format cannot express, so a hint meant for the model the caller
    # chose does not stop another provider from answering. An explicit
    # cache "id" names content the prompt relies on and stays.
    #
    # :nodoc:
    def fallback_caching(caching : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      names = cache_option_names
      return caching unless names

      dropped = caching.keys - names - ["id"]
      return caching if dropped.empty?

      CrystalLLM.logger.debug do
        "CrystalLLM left out #{dropped.map { |name| ":#{name}" }.join(", ")} from caching on a fallback to " \
        "#{@provider.name}, which has no use for it"
      end
      caching.reject { |name, _| dropped.includes?(name) }
    end

    # Returns whether this wire format takes a cache key.
    #
    # :nodoc:
    def cache_key? : Bool
      cache_option_names.try(&.includes?("key")) || false
    end

    # Writes the chat's safety identifier into the request payload and
    # returns it. The default drops the value with a debug log, so
    # providers with no equivalent field simply omit it. Protocols whose
    # API accepts one override this.
    #
    #     def apply_end_user(payload : Payload, identifier : String) : Payload
    #       payload.merge({"safety_identifier" => JSON::Any.new(identifier)})
    #     end
    def apply_end_user(payload : Payload, identifier : String) : Payload
      CrystalLLM.logger.debug do
        "#{@provider.name} has no safety identifier parameter, dropping #{identifier}"
      end
      payload
    end

    # Writes the chat's context compaction options into the request payload
    # and returns it. *compaction* is the provider-neutral Hash from
    # `Chat#with_compaction`. The default drops it with a debug log, so
    # providers that manage context themselves simply ignore the request.
    # Protocols whose API compacts server-side override this, mapping the
    # options they support and logging the ones they do not.
    #
    #     def apply_compaction(payload : Payload, compaction : Payload) : Payload
    #       payload.merge(json(context_management: [{type: "compaction"}]))
    #     end
    def apply_compaction(payload : Payload, compaction : Payload) : Payload
      CrystalLLM.logger.debug do
        "#{@provider.name} has no context compaction parameter, dropping #{compaction.to_json}"
      end
      payload
    end

    # Returns the completion request's HTTP headers with anything context
    # compaction requires added. The default changes nothing; protocols that
    # gate compaction behind a beta header override this.
    def apply_compaction_headers(headers : Headers, compaction : Payload) : Headers
      headers
    end

    # The alias table mapping portable server tool names to this protocol's
    # wire format. Protocols with provider-tool support override this; nil
    # means the protocol has no provider-tool support at all.
    def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
      nil
    end

    # Counts the input tokens a chat request would use.
    def count_tokens(messages : Array(Message), *, tools : ToolSet, tool_prefs : Payload? = nil,
                     thinking : Thinking::Config? = nil, schema : Payload? = nil, citations : Bool = false,
                     caching : Caching = nil) : Int64
      messages = flatten_messages(messages)
      tools = flatten_tools(tools)
      unsupported_operation("count_tokens") do
        payload = nil
        begin
          payload = render_count_tokens_payload(
            messages,
            tools: tools,
            tool_prefs: tool_prefs,
            model: request_model,
            schema: schema,
            thinking: thinking,
            citations: citations,
            caching: caching
          )
          parse_count_tokens_response post_count_tokens(payload)
        rescue error : Error
          claim_error(error, payload)
          raise error
        end
      end
    end

    def list_models : Array(Model)
      unsupported_operation("list_models") do
        response = @connection.get models_url
        parse_list_models_response response, @provider.slug
      end
    end

    def tokenize(text : String, *, model : String?) : Tokenization
      unsupported_operation("tokenize") do
        payload = render_tokenization_payload(text, model: model)
        response = @connection.post tokenization_url, payload
        parse_tokenization_response(response, model: model)
      end
    end

    # Asks the provider to compact *messages* into one Message.
    def compact(messages : Array(Message), *, headers : Headers = Headers.new,
                before_request : Array(BeforeRequest) = [] of BeforeRequest,
                usage_recorder : UsageRecorder? = nil) : Message
      unsupported_operation("compact") do
        payload = nil
        begin
          payload = request = apply_before_request_hooks(render_compaction_payload(messages), before_request)
          track_usage("chat", on_finish: usage_recorder) do |tracker|
            url = compaction_url
            response = @connection.post(url, request, usage: tracker) do |http_request|
              merge_request_headers(http_request, headers)
            end
            parse_compaction_response(response)
          end
        rescue error : Error
          claim_error(error, payload)
          raise error
        end
      end
    end

    # *with* is whatever `Attachment.wrap` takes: a path, a URL, an IO, an
    # Attachment, or an Array of them.
    def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
              title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : Embedding
      unsupported_operation("embed") do
        attachments = Attachment.wrap(sources, config: @config)
        raise UnsupportedAttachmentError.new(attachments.first.mime_type) if !attachments.empty? && !embedding_media?

        track_usage("embedding") do |tracker|
          payload = render_embedding_payload(text, model: model, dimensions: dimensions, task_type: task_type,
            title: title, with: attachments, provider_options: provider_options)
          response = @connection.post(embedding_url(model: model), payload, usage: tracker)
          ensure_embedding_per_text(parse_embedding_response(response, model: model, text: text), text, attachments,
            response)
        end
      end
    end

    # :nodoc:
    def render_embedding(text : EmbeddingInput, *, model : String?, dimensions : Int32? = nil,
                         task_type : String? = nil, title : String? = nil,
                         provider_options : Payload = Payload.new) : Payload
      render_embedding_payload(text, model: model, dimensions: dimensions, task_type: task_type, title: title,
        provider_options: provider_options)
    end

    def moderate(input : ModerationInput, *, model : String?, with sources = nil,
                 provider_options : Payload = Payload.new) : Moderation
      unsupported_operation("moderate") do
        track_usage("moderation") do |tracker|
          payload = render_moderation_payload(input, model: model, with: Attachment.wrap(sources, config: @config),
            provider_options: provider_options)
          response = @connection.post moderation_url, payload, usage: tracker
          parse_moderation_response(response, model: model)
        end
      end
    end

    # Generates images. Returns the Image, an Array of them when the
    # provider returned several, or nil when it returned none. *with* is
    # whatever `Attachment.wrap` takes, and *mask* one such source.
    def paint(prompt : String, *, model : String?, size : String?, count : Int32? = nil, with sources = nil, mask = nil,
              provider_options : Payload = Payload.new) : Image | Array(Image) | Nil
      unsupported_operation("paint") do
        references = sources.nil? ? nil : Attachment.wrap(sources, config: @config)
        mask_attachment = mask.nil? ? nil : Attachment.wrap(mask, config: @config).first?
        track_usage("image") do
          validate_paint_inputs!(with: references, mask: mask_attachment)
          payload = render_image_payload(prompt, model: model, size: size, count: count, with: references,
            mask: mask_attachment, provider_options: provider_options)
          response = post_image(payload, with: references, mask: mask_attachment)
          images = parse_image_responses(response, model: model)
          images.each { |image| image.config = @config }
          result : Image | Array(Image) | Nil = images.size <= 1 ? images.first? : images
          result
        end
      end
    end

    def post_image(payload : Body, *, with attachments : Array(Attachment)?, mask : Attachment?) : Transport::Response
      @connection.post images_url(with: attachments, mask: mask), payload, usage: @usage_tracker
    end

    # Returns every Image in an image generation response, as an Array. The
    # default asks for the one image `parse_image_response` reads; protocols
    # whose API can return several images per request override it. Only the
    # first image carries the call's usage, so summing across the array
    # gives the cost of the call.
    def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
      # Not `[image].compact`: on a protocol without the seam that is an
      # `Array(NoReturn)`, which does not compile.
      images = [] of Image
      parse_image_response(response, model: model).try { |image| images << image }
      images
    end

    # Video generation is asynchronous on every provider: this submits the
    # job and returns a VideoJob, whose `refresh` and `video` poll and
    # download through this protocol instance.
    def animate_later(prompt : String?, *, model : String?, with sources = nil,
                      extend source : Video | FileSource | Nil = nil,
                      provider_options : Payload = Payload.new) : VideoJob
      unsupported_operation("animate_later") do
        raise ArgumentError.new("with: and extend: cannot be combined") if !sources.nil? && source

        if source
          payload = render_video_extension_payload(prompt, model: model, extend: source,
            provider_options: provider_options)
          url = video_extension_url
        else
          attachments = Attachment.wrap(sources, config: @config)
          validate_animate_inputs!(with: attachments)
          payload = render_video_payload(prompt, model: model, with: attachments,
            provider_options: provider_options)
          url = video_request_url(payload)
        end
        response = post_video(url, payload)
        parse_video_job(response, **parse_video_request(payload), model: model)
      end
    end

    # Returns the duration in seconds and the resolution a rendered video
    # request asked for, so the VideoJob keeps them. Protocols whose API
    # names them differently override `video_request_settings`.
    def parse_video_request(payload : Body) : NamedTuple(duration: Int64 | Float64 | Nil, resolution: String?)
      settings = video_request_settings(video_request_fields(payload))
      {duration: parse_video_seconds(settings["duration"]?), resolution: Support::JSONValue.string?(settings["resolution"]?)}
    end

    def video_request_settings(request : Payload) : Payload
      request.select("duration", "resolution")
    end

    def parse_video_seconds(value : JSON::Any?) : Int64 | Float64 | Nil
      case raw = value.try(&.raw)
      when Int64, Float64 then raw
      when String
        seconds = raw.rchop("s")
        seconds.to_i64? || seconds.to_f64?
      end
    end

    def post_video(url : String, payload : Body) : Transport::Response
      @connection.post url, payload, idempotent: false
    end

    def video_request_url(payload : Body) : String
      video_url
    end

    def video_extension_url : String
      video_url
    end

    def render_video_extension_payload(prompt : String?, *, model : String?, extend source : Video | FileSource,
                                       provider_options : Payload = Payload.new) : Body
      raise Error.new("#{@provider.name} doesn't support video extension")
    end

    # The video to extend, as the one Attachment a request carries.
    def video_extension_attachment(source : Video | FileSource) : Attachment
      if source.is_a?(Video)
        source = (url = source.url) ? url : IO::Memory.new(source.to_blob)
      end
      attachments = if source.is_a?(IO)
                      [Attachment.new(source, filename: "video.mp4", config: @config)]
                    else
                      Attachment.wrap(source, config: @config)
                    end
      raise ArgumentError.new("extend: takes exactly one video") unless attachments.size == 1

      attachment = attachments.first
      raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.video?

      attachment
    end

    def refresh_video_job(job : VideoJob) : VideoJob::State
      unsupported_operation("refresh_video_job") do
        parse_video_job_status @connection.get(video_job_url(job)), job: job
      end
    end

    def find_video_job(id : String, *, model : String?) : VideoJob
      unsupported_operation("find_video_job") do
        VideoJob.new(id: id, protocol: self, model: model).refresh
      end
    end

    # Generates speech. With *on_chunk* the audio is streamed and each
    # SpeechChunk is handed to it; the whole Speech is returned either way.
    def speak(input : String, *, model : String?, voice : String?, format : String?,
              provider_options : Payload = Payload.new, on_chunk : Proc(SpeechChunk, Nil)? = nil) : Speech
      on_chunk = guard_block(on_chunk)
      unsupported_operation("speak") do
        track_usage("speech") do |tracker|
          payload = render_speech_payload(input, model: model, voice: voice, format: format,
            provider_options: provider_options)
          if on_chunk
            stream_speech(payload, model: model, voice: voice, format: format) { |chunk| on_chunk.call(chunk) }
          else
            response = @connection.post speech_url(model: model), payload, usage: tracker
            parse_speech_response(response, model: model, voice: voice, format: format)
          end
        end
      end
    end

    # Streams speech, yielding SpeechChunk objects and returning the final
    # Speech. Protocols whose provider streams audio override this, usually
    # with `stream_speech_response`.
    def stream_speech(payload : Body, *, model : String?, voice : String?, format : String?,
                      &_block : SpeechChunk ->) : Speech
      raise Error.new("#{@provider.name} doesn't support streaming speech with this protocol")
    end

    def stream_speech_response(url : String, payload : Body, *, model : String?, voice : String?, format : String?,
                               &block : SpeechChunk ->) : Speech
      empty_response = Transport::Response.new(status: 200, body: "")
      audio = parse_speech_response(empty_response, model: model, voice: voice, format: format)
      response = stream_binary(url, payload) do |data|
        block.call SpeechChunk.new(data: data, format: audio.format, mime_type: audio.mime_type)
      end
      parse_speech_response(response, model: model, voice: voice, format: format)
    end

    # Returns the provider options that speak in the voice of the recording
    # *sample*, to merge under the caller's own. The default takes none.
    def render_voice_sample(sample) : Payload
      raise ArgumentError.new("#{@provider.name} speak does not accept voice_sample")
    end

    # Returns the provider options that ask for *timestamps*, to merge under
    # the caller's own. The default takes none.
    def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                     streaming : Bool = false) : Payload
      return Payload.new if timestamps.nil?

      raise ArgumentError.new("This transcription protocol does not support timestamps")
    end

    # Transcribes audio. With *on_chunk* the transcription is streamed and
    # each TranscriptionChunk is handed to it. *speaker_references* is
    # whatever `Attachment.wrap` takes.
    def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                   format : String? = nil,
                   speaker_names : Array(String)? = nil, speaker_references = nil,
                   provider_options : Payload = Payload.new, prompt : String? = nil,
                   temperature : Float64? = nil,
                   on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : Transcription
      on_chunk = guard_block(on_chunk)
      unsupported_operation("transcribe") do
        references = speaker_references.nil? ? nil : Attachment.wrap(speaker_references, config: @config)
        track_usage("transcription") do |tracker|
          file_part = build_audio_file_part(audio_file)
          payload = render_transcription_payload(file_part, model: model, language: language, format: format,
            speaker_names: speaker_names, speaker_references: references, provider_options: provider_options,
            prompt: prompt, temperature: temperature)
          if on_chunk
            stream_transcription(payload, model: model) { |chunk| on_chunk.call(chunk) }
          else
            response = @connection.post transcription_url, payload, usage: tracker
            parse_transcription_response(response, model: model)
          end
        end
      end
    end

    # Streams a transcription, yielding TranscriptionChunk objects and
    # returning the final Transcription. Protocols whose provider streams
    # transcriptions override this.
    def stream_transcription(payload : Body, *, model : String?, &_block : TranscriptionChunk ->) : Transcription
      raise_transcription_streaming_unsupported
    end

    # :nodoc:
    def raise_transcription_streaming_unsupported : NoReturn
      raise Error.new("#{@provider.name} doesn't support streaming transcription")
    end

    # Whether the protocol can embed media attachments alongside text.
    # Protocols that support multimodal embeddings override this and read
    # the `with:` Array of Attachments in `render_embedding_payload`.
    def embedding_media? : Bool
      false
    end

    def ocr(file : FileSource, *, model : String?, pages : Array(Int32)? = nil,
            provider_options : Payload = Payload.new) : OCR
      unsupported_operation("ocr") do
        track_usage("ocr") do |tracker|
          payload = render_ocr_payload(file_attachment(file), model: model, pages: pages,
            provider_options: provider_options)
          response = @connection.post ocr_url, payload, usage: tracker
          parse_ocr_response(response, model: model)
        end
      end
    end

    def rerank(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?, top_n : Int32? = nil,
               provider_options : Payload = Payload.new) : Rerank
      unsupported_operation("rerank") do
        track_usage("rerank") do |tracker|
          payload = render_rerank_payload(query, documents, model: model, top_n: top_n,
            provider_options: provider_options)
          response = @connection.post rerank_url, payload, usage: tracker
          parse_rerank_response(response, model: model, documents: documents)
        end
      end
    end

    def cache_content(content : String?, *, model : String?, ttl : Message::CacheTTL? = nil,
                      instructions : String? = nil, with sources = nil) : CachedContent
      unsupported_operation("cache_content") do
        payload = render_cache_payload(content, model: model, ttl: ttl, instructions: instructions,
          attachments: Attachment.wrap(sources, config: @config))
        response = @connection.post caches_url, payload, idempotent: false
        parse_cache_response(response.body)
      end
    end

    # :nodoc:
    def judge(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question), model : String?,
              with sources = nil,
              provider_options : Payload = Payload.new) : Judgment
      unsupported_operation("judge") do
        track_usage("judgment") do |tracker|
          payload = render_judgment_payload(input, questions: questions, model: model,
            with: Attachment.wrap(sources, config: @config), provider_options: provider_options)
          response = @connection.post judgment_url, payload, usage: tracker
          parse_judgment_response(response, questions: questions)
        end
      end
    end

    def find_cache(name : String) : CachedContent
      unsupported_operation("find_cache") do
        response = @connection.get cache_url(name)
        parse_cache_response(response.body)
      end
    end

    def delete_cache(name : String) : Bool
      unsupported_operation("delete_cache") do
        @connection.delete cache_url(name)
        true
      end
    end

    def extend_cache(name : String, *, ttl : Message::CacheTTL?) : CachedContent
      unsupported_operation("extend_cache") do
        response = @connection.patch cache_url(name), render_cache_update_payload(ttl: ttl)
        parse_cache_response(response.body)
      end
    end

    # ------------------------------------------------------------------
    # Operations of the protocols a provider registers under a fixed name.
    # Provider checks that the protocol is registered (or supports batches)
    # before it calls one, so these only answer for a protocol registered
    # under the name without defining the operation.
    # ------------------------------------------------------------------

    # Uploads *file* to the provider's Files API. Defined by
    # `Protocols::Files`, which a provider registers as `files`.
    def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
               expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
               provider_options : Payload = Payload.new) : UploadedFile
      raise Error.new("#{slug} doesn't support file uploads")
    end

    # Fetches the metadata of an uploaded file.
    def find(file_id : String) : UploadedFile
      raise Error.new("#{slug} doesn't support file uploads")
    end

    # Fetches the bytes of an uploaded file, as a String holding them.
    def download(file_id : String) : String
      raise Error.new("#{slug} doesn't support file uploads")
    end

    # Lists the files stored under *uri*.
    def list_uris(uri : String) : Array(String)
      raise Error.new("#{slug} doesn't support file listing")
    end

    # Searches the web. Defined by the protocol a provider registers as `web`.
    def search(query : String, *, limit : Int32? = nil, domains : Array(String)? = nil, recency : String? = nil,
               provider_options : Payload = Payload.new) : WebSearch
      raise Error.new("#{@provider.name} doesn't support web search")
    end

    # Reads a web page. Defined by the protocol a provider registers as `web`.
    def fetch(url : String, *, provider_options : Payload = Payload.new) : WebPage
      raise Error.new("#{@provider.name} doesn't support web page fetching")
    end

    # Creates a custom voice. Defined, with the other voice operations, by the
    # protocol a provider registers as `voices`. ruby_llm names them `create`,
    # `find`, `list`, and `delete`, which here belong to `Protocols::Files`.
    def create_voice(sample : FileSource, *, name : String, consent : FileSource? = nil, language : String? = nil,
                     provider_options : Payload = Payload.new) : Voice
      raise Error.new("#{slug} doesn't support custom voices")
    end

    def find_voice(id : String) : Voice
      raise Error.new("#{slug} doesn't support custom voices")
    end

    def list_voices : Array(Voice)
      raise Error.new("#{slug} doesn't support custom voices")
    end

    def delete_voice(id : String) : Nil
      raise Error.new("#{slug} doesn't support custom voices")
    end

    # Creates a vector store. Defined, with the other vector store operations,
    # by the protocol a provider registers as `vector_stores`. ruby_llm names
    # them `create`, `find`, `list`, `delete`, `add`, `remove`, and
    # `documents`.
    def create_vector_store(name : String, *, provider_options : Payload = Payload.new) : VectorStore
      raise Error.new("#{slug} doesn't support vector stores")
    end

    def find_vector_store(id : String) : VectorStore
      raise Error.new("#{slug} doesn't support vector stores")
    end

    def list_vector_stores : Array(VectorStore)
      raise Error.new("#{slug} doesn't support vector stores")
    end

    def delete_vector_store(id : String) : Nil
      raise Error.new("#{slug} doesn't support vector stores")
    end

    def add_vector_store_document(store_id : String, file : FileSource, *,
                                  attributes : Payload = Payload.new) : VectorStore::Document
      raise Error.new("#{slug} doesn't support vector stores")
    end

    def remove_vector_store_document(store_id : String, document_id : String) : Nil
      raise Error.new("#{slug} doesn't support vector stores")
    end

    def list_vector_store_documents(store_id : String) : Array(VectorStore::Document)
      raise Error.new("#{slug} doesn't support vector stores")
    end

    # Lists the stored files, fetching pages as they are iterated.
    def list(*, uri : String? = nil) : Iterator(UploadedFile)
      raise Error.new("#{slug} doesn't support file listing")
    end

    # Deletes the file *file_id* names. Returns the provider's response, for
    # a caller that confirms it, or nil when there is none to give.
    def delete(file_id : String) : Transport::Response?
      raise Error.new("#{slug} doesn't support file deletion")
    end

    # The id *file_id* names, as `UploadedFile#id` holds it.
    def parse_file_id(file_id : String) : String
      file_id
    end

    # Whether *error* says the provider no longer has the file.
    def missing_file?(error : Error) : Bool
      error.response.try(&.status) == 404
    end

    # Submits *requests* as one batch and returns its description. Defined
    # by the batch module a provider composes into a protocol with
    # `protocol name, Klass, batches: Module`.
    def create_batch(requests : Array(Payload)) : Payload
      raise Error.new("#{slug} doesn't support batch requests")
    end

    def find_batch(id : String) : Payload
      raise Error.new("#{slug} doesn't support batch requests")
    end

    def cancel_batch(id : String) : Payload
      raise Error.new("#{slug} doesn't support batch requests")
    end

    def batch_results(id : String) : Array(Batch::Result)
      raise Error.new("#{slug} doesn't support batch requests")
    end

    # Reads a batch's provider status as "pending", "succeeded", "failed",
    # or "cancelled". The default knows only whether the batch completed.
    def parse_batch_status(raw_status : String?, *, completed : Bool) : String
      completed ? "succeeded" : "pending"
    end

    # Starts a research job. Defined by the protocol a provider registers
    # as `research`.
    def create_research_job(prompt : String, *, agent : String?, with sources = nil,
                            provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)? = nil,
                            provider_options : Payload = Payload.new) : ResearchJob
      raise Error.new("#{slug} doesn't support research")
    end

    def find_research_job(id : String) : ResearchJob
      raise Error.new("#{slug} doesn't support research")
    end

    # Fetches the state of a research job. *timeout* limits the request, in
    # seconds.
    def refresh_research_job(job : ResearchJob, *, timeout : Float64? = nil) : ResearchJob::State
      raise Error.new("#{slug} doesn't support research")
    end

    # Asks the provider to cancel a research job and returns its state.
    def cancel_research_job(job : ResearchJob, *, timeout : Float64? = nil) : ResearchJob::State
      raise Error.new("#{slug} doesn't support research")
    end

    # ------------------------------------------------------------------
    # Errors, request shapes, and message preprocessing.
    # ------------------------------------------------------------------

    # What the provider wrote about the error in *response*, or nil. A
    # protocol whose errors read differently from its provider's overrides
    # it; like `Provider#parse_error`, an override may return a `JSON::Any`.
    def parse_error(response : Transport::Response) : String | JSON::Any | Nil
      @provider.parse_error(response)
    end

    # :nodoc:
    def slug : String
      @provider.slug
    end

    # :nodoc:
    def parse_error_code(response : Transport::Response) : String?
      @provider.parse_error_code(response)
    end

    # :nodoc:
    def error_class_for(status : Int32) : Transport::ErrorMiddleware::ErrorClass?
      @provider.error_class_for(status)
    end

    # The transport asks whoever parses an error for the status a 2xx
    # response really means; a protocol answers as its provider does.
    #
    # :nodoc:
    def error_status(response : Transport::Response) : Int32?
      @provider.error_status(response)
    end

    # Returns a RequestShape describing *payload*, a conversation request
    # this protocol rendered. `Error#request_shape` asks for it when the
    # request fails. The default returns nil; protocols that render
    # conversations override it, naming each turn's role and measuring its
    # parts:
    #
    #     def parse_request_shape(payload : Payload) : RequestShape?
    #       turns = payload["messages"].as_a.map_with_index do |message, index|
    #         text = RequestShape::Part.new(kind: :text, size: message["content"].as_s.size)
    #         RequestShape::Turn.new(index: index, role: message["role"].as_s, parts: [text])
    #       end
    #       RequestShape.new(turns: turns)
    #     end
    def parse_request_shape(payload : Payload) : RequestShape?
      nil
    end

    # A description must not raise inside the rescue that asks for it.
    #
    # :nodoc:
    def request_shape(payload : Payload) : RequestShape?
      parse_request_shape(payload)
    rescue error
      CrystalLLM.logger.debug { "#{self.class} could not describe its request: #{error.class}" }
      nil
    end

    # Prepares *message* for this protocol: drops the native content of
    # another model, replaces attachments the protocol cannot send through
    # *unsupported_attachment*, and uploads large files when the provider
    # takes file references.
    def preprocess_message(message : Message, *,
                           unsupported_attachment : UnsupportedAttachmentHandler? = nil) : Message
      message = without_foreign_native_content(message) if foreign_native_content?(message)
      return message if message.attachments.empty?

      upload = message.role == "user" && auto_upload_large_files?
      prepared = message.attachments.map do |attachment|
        replacement = replace_unsupported_attachment(attachment, unsupported_attachment, message)
        upload ? preprocess_attachment(replacement) : replacement
      end
      same = prepared.size == message.attachments.size &&
             prepared.each_with_index.all? { |attachment, index| attachment.same?(message.attachments[index]) }
      return message if same

      message.with_attachments(prepared)
    end

    # :nodoc:
    def supported_attachment?(attachment : Attachment) : Bool
      true
    end

    # A provider can delete a file CrystalLLM uploaded for an attachment.
    # When a request fails naming such a file, or with a 404 that names
    # none, the attachments forget those uploads so the next request uploads
    # them again. Returns the uploads it forgot.
    def discard_missing_uploads(messages : Array(Message), error : Error) : Array(UploadedFile)
      scope = provider_upload_scope
      missing_uploads(messages, error, scope).map do |(attachment, upload)|
        attachment.provider_uploads.delete(scope)
        StoredUploads.new(@provider, attachment.provider_file_store).forget(upload)
        upload
      end
    end

    # The with_caching options this wire format can express, or nil when
    # it ignores the ones it has no use for.
    private def cache_option_names : Array(String)?
      nil
    end

    # The model a chat request is for.
    private def request_model : Model
      @model || raise ArgumentError.new("#{self.class} was built without a model, which this request needs")
    end

    private def unsupported_parameter_error(error : Error) : Error
      response = error.response
      return error unless error.class == BadRequestError && response

      field = parse_unsupported_parameter(response)
      return error unless field

      parameter = field.is_a?(Symbol) ? field.to_s : wire_parameters.fetch(field, field)
      unsupported = UnsupportedParameterError.new(nil, parameter: parameter, response: response,
        provider: error.provider, provider_message: error.provider_message, error_code: error.error_code,
        redact: @provider.config.redact_error_messages)
      unsupported.request_field = field if field.is_a?(String)
      unsupported
    end

    # An error raised before the request went out answers no request.
    private def claim_error(error : Error, payload : Payload?) : Nil
      return if error.request_protocol || error.response.nil? || payload.nil?

      error.request_protocol = self
      error.request_payload = payload
    end

    private def resolve_provider_tools_for_request(
      entries : Array(CrystalLLM::Tools::ProviderTools::Entry)?,
    ) : CrystalLLM::Tools::ProviderTools::Resolution?
      return nil if entries.nil? || entries.empty?

      aliases = server_tool_aliases
      unless aliases
        raise UnsupportedServerToolError.new(
          "#{@provider.name} has no provider-tool support through CrystalLLM yet. " \
          "Request options in the provider vocabulary can be set with with_provider_options.")
      end

      CrystalLLM::Tools::ProviderTools.resolve(entries, aliases: aliases, owner: @provider.name)
    end

    private def merge_tool_headers(tool_headers : Headers, headers : Headers) : Headers
      tool_headers.merge(headers)
    end

    private def apply_provider_tools(payload : Payload,
                                     entries : Array(CrystalLLM::Tools::ProviderTools::Entry)) : Payload
      resolution = resolve_provider_tools_for_request(entries)
      return payload unless resolution

      payload = Support::Utils.deep_merge(payload, resolution.payload) unless resolution.payload.empty?
      merge_server_tool_entries(payload, resolution.tools) unless resolution.tools.empty?
      payload
    end

    # Provider tools join function tools in the payload's tools array. The
    # entry shape comes from the alias table or the caller's raw Hash.
    private def merge_server_tool_entries(payload : Payload, entries : Array(JSON::Any)) : Nil
      existing = payload["tools"]?
      list = case raw = existing.try(&.raw)
             when Nil   then [] of JSON::Any
             when Array then raw
             else            [existing.as(JSON::Any)]
             end
      payload["tools"] = JSON::Any.new(list + entries)
    end

    private def apply_tool_search(payload : Payload) : Payload
      payload
    end

    private def ensure_embedding_per_text(embedding : Embedding, text : EmbeddingInput,
                                          attachments : Array(Attachment),
                                          response : Transport::Response) : Embedding
      vectors = embedding.raw_vectors
      count = vectors.nil? ? 0 : vectors.size
      return embedding if !attachments.empty? || !text.is_a?(Array) || count == text.size

      raise Error.new("Expected #{text.size} embeddings, got #{count}", response: response)
    end

    # Accounts for the provider attempts the block makes as one *operation*.
    # The block receives the tracker to hand to `@connection.post(...,
    # usage: tracker)`; it is also `@usage_tracker` while the block runs.
    private def track_usage(operation : String, *, on_finish : UsageRecorder? = nil, model_id : String? = nil,
                            & : Accounting::Usage::Tracker -> _)
      tracker = Accounting::Usage::Tracker.new(
        operation: operation,
        provider: @provider,
        model: @model,
        model_id: model_id,
        config: @config,
        on_finish: on_finish
      )
      @usage_tracker = tracker
      begin
        result = yield tracker
        tracker.succeed(result)
        result
      rescue error
        tracker.fail_pending(error)
        raise error
      ensure
        tracker.cancel_pending
        @usage_tracker = nil
      end
    end

    private def apply_before_request_hooks(payload : Payload, hooks : Array(BeforeRequest)) : Payload
      return payload if hooks.empty?

      copy = Support::Utils.deep_dup(payload)
      hooks.each(&.call(copy))
      copy
    end

    private def auto_upload_large_files? : Bool
      @config.auto_upload_large_files && @provider.files? && provider_file_references?
    end

    # Whether the wire format can refer to an uploaded file.
    private def provider_file_references? : Bool
      false
    end

    private def preprocess_attachment(attachment : Attachment) : Attachment
      return attachment if attachment.provider_file?
      return attachment unless upload_large_attachment?(attachment)

      Attachment.new(provider_upload(attachment), resolution: attachment.resolution,
        processing: attachment.processing, config: @config)
    end

    private def supported_message_attachment?(message : Message, attachment : Attachment) : Bool
      supported_attachment?(attachment)
    end

    private def replace_unsupported_attachment(attachment : Attachment, handler : UnsupportedAttachmentHandler?,
                                               message : Message) : Attachment
      return attachment if handler.nil? || supported_message_attachment?(message, attachment)

      replacement = handler.call(attachment)
      return attachment if replacement.nil?
      unless supported_message_attachment?(message, replacement)
        raise UnsupportedAttachmentError.new(replacement.mime_type)
      end

      replacement
    end

    # Uploads are memoized per provider on the attachment itself, so a chat
    # that switches providers uploads once to each rather than replaying
    # another provider's file reference. An upload past its provider
    # retention window is replaced rather than reused.
    private def provider_upload(attachment : Attachment) : UploadedFile
      scope = provider_upload_scope
      upload = attachment.provider_uploads[scope]?
      return upload if upload && !upload.expired? && !StoredUploads.deleted?(@provider, upload.id)

      options = provider_file_upload_options(attachment)
      attachment.provider_uploads[scope] = StoredUploads.new(@provider, attachment.provider_file_store).fetch do
        @provider.upload_file(attachment,
          filename: Support::JSONValue.string?(options["filename"]?),
          purpose: Support::JSONValue.string?(options["purpose"]?),
          expires_in: Support::JSONValue.integer?(options["expires_in"]?),
          uri: Support::JSONValue.string?(options["uri"]?),
          content_type: Support::JSONValue.string?(options["content_type"]?),
          provider_options: options["provider_options"]?.try(&.as_h?) || Payload.new)
      end
    end

    # A file id belongs to the account that uploaded it, so the memo is keyed
    # by the credentials in play as well as the provider: a chat moved to
    # another Context uploads again instead of replaying a foreign id. The
    # credentials themselves are hashed so the attachment never carries them.
    private def provider_upload_scope : String
      "#{@provider.slug}:#{Digest::SHA256.hexdigest(@provider.settings.join('\0'))}"
    end

    private def missing_uploads(messages : Array(Message), error : Error,
                                scope : String) : Array({Attachment, UploadedFile})
      uploads = attachment_uploads(messages, scope)
      named = uploads.select { |(_, upload)| names_file?(error, upload.id) }
      named.empty? && error.response.try(&.status) == 404 ? uploads : named
    end

    private def attachment_uploads(messages : Array(Message), scope : String) : Array({Attachment, UploadedFile})
      messages.flat_map(&.attachments).uniq(&.object_id).compact_map do |attachment|
        attachment.provider_uploads[scope]?.try { |upload| {attachment, upload} }
      end
    end

    private def names_file?(error : Error, id : String) : Bool
      body = error.response.try(&.body)
      body_text = body.try { |value| value.as_s? || (value.raw.nil? ? "" : value.to_json) }
      [error.message, body_text].any? { |text| text.to_s.includes?(id) }
    end

    private def upload_large_attachment?(attachment : Attachment) : Bool
      size = attachment.byte_size
      !size.nil? && size > default_large_file_upload_threshold && provider_file_attachable?(attachment)
    end

    # The size in bytes past which an attachment is uploaded instead of
    # sent inline. The default never uploads.
    private def default_large_file_upload_threshold : Float64
      Float64::INFINITY
    end

    private def provider_file_attachable?(attachment : Attachment) : Bool
      false
    end

    # The options a large attachment is uploaded with: any of "filename",
    # "purpose", "expires_in", "uri", "content_type", and "provider_options".
    private def provider_file_upload_options(attachment : Attachment) : Payload
      Payload.new
    end

    private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
      return if attachments.nil? && mask.nil?

      raise UnsupportedAttachmentError.new("image reference")
    end

    private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
      return if attachments.empty?

      raise UnsupportedAttachmentError.new("video reference image")
    end

    private def file_attachment(file : FileSource) : Attachment
      file.is_a?(Attachment) ? file : Attachment.new(file, config: @config)
    end

    private def build_audio_file_part(audio_file : FileSource) : Transport::Multipart::FilePart
      attachment = file_attachment(audio_file)
      source = attachment.source
      if attachment.path? && source.is_a?(Path)
        Transport::Multipart::FilePart.new(source.expand, attachment.mime_type, audio_file_name(attachment))
      else
        Transport::Multipart::FilePart.new(IO::Memory.new(attachment.content || ""), attachment.mime_type,
          audio_file_name(attachment))
      end
    end

    # Providers reject audio whose filename carries no extension, which a URL
    # or an IO often has none of, so the detected format supplies one.
    private def audio_file_name(attachment : Attachment) : String
      name = attachment.filename.to_s
      name = "audio" if name.empty?
      attachment.extension ? name : "#{name}.#{attachment.format}"
    end

    # The scalar fields of a video request, whichever way it is encoded.
    private def video_request_fields(payload : Body) : Payload
      return payload if payload.is_a?(Payload)

      fields = Payload.new
      payload.each do |name, value|
        case value
        when String, Int64, Float64, Bool then fields[name] = JSON::Any.new(value)
        when Int32                        then fields[name] = JSON::Any.new(value.to_i64)
        end
      end
      fields
    end

    private def post_count_tokens(payload : Payload) : Transport::Response
      @connection.post count_tokens_url, payload
    end

    private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
      # The URL is read first: as an argument of a call with a block, a seam
      # that is not implemented would leave the call untyped, and Crystal
      # raises a plain Exception for it instead of the NotImplementedError.
      url = completion_url
      response = @connection.post(url, payload, usage: @usage_tracker) do |request|
        merge_request_headers(request, additional_headers)
      end
      parse_completion_response response
    end

    private def parse_completion_response(response : Transport::Response) : Message
      body = response.body
      raw = body.raw
      if raw.nil? || ((raw.is_a?(String) || raw.is_a?(Array) || raw.is_a?(Hash)) && raw.empty?)
        raise Error.new("Provider returned an empty response body", response: response)
      end
      raise unreadable_response(response) unless raw.is_a?(Hash)

      message = parse_completion_body(body, raw: response)
      raise Error.new("Provider returned no completion message", response: response) unless message

      message
    rescue error : KeyError | TypeCastError | IndexError | NilAssertionError
      raise unreadable_response(response, error)
    rescue error : ::Exception
      # What `JSON::Any#[]` raises when the value is not a Hash or an Array.
      raise error unless error.class == ::Exception

      raise unreadable_response(response, error)
    end

    private def unreadable_response(response : Transport::Response, cause : Exception? = nil) : Error
      Error.new("Provider returned an unreadable response body", response: response, cause: cause)
    end
  end
end
