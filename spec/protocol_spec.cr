# ported from spec/ruby_llm/protocol_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./support/fake_provider"
require "./support/judge_helpers"

private NO_QUESTIONS = {} of String => CrystalLLM::Judge::Question

# Implements the seams of every operation FakeLLM::Chat leaves out, in a
# wire format of its own: each operation posts a JSON object (or a form) to
# an endpoint named after it and reads a small JSON object back.
private class ProtocolSpecFull < FakeLLM::Chat
  def render_moderation_payload(input : ModerationInput, *, model : String?,
                                with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                                provider_options : Payload = Payload.new) : Payload
    names = attachments.empty? ? nil : attachments.map(&.filename)
    compact(json(model: model, input: input, attachments: names)).merge(provider_options)
  end

  def moderation_url : String
    "moderations"
  end

  def parse_moderation_response(response : CrystalLLM::Transport::Response, *, model : String?) : CrystalLLM::Moderation
    CrystalLLM::Moderation.new(id: response.body["id"]?.try(&.as_s?), model: model,
      results: [] of CrystalLLM::Moderation::Result)
  end

  def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                           with attachments : Array(CrystalLLM::Attachment)? = nil,
                           mask : CrystalLLM::Attachment? = nil, provider_options : Payload = Payload.new) : Body
    compact(json(model: model, prompt: prompt, size: size, n: count,
      images: attachments.try(&.map(&.filename)), mask: mask.try(&.filename))).merge(provider_options)
  end

  def images_url(*, with attachments : Array(CrystalLLM::Attachment)? = nil,
                 mask : CrystalLLM::Attachment? = nil) : String
    attachments || mask ? "images/edits" : "images"
  end

  def parse_image_response(response : CrystalLLM::Transport::Response, *, model : String?) : CrystalLLM::Image?
    response.body["url"]?.try(&.as_s?).try { |url| CrystalLLM::Image.new(url: url, model: model) }
  end

  def parse_image_responses(response : CrystalLLM::Transport::Response, *, model : String?) : Array(CrystalLLM::Image)
    urls = response.body["urls"]?.try(&.as_a?)
    return super unless urls

    urls.map { |url| CrystalLLM::Image.new(url: url.as_s, model: model) }
  end

  def render_video_payload(prompt : String?, *, model : String?,
                           with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                           provider_options : Payload = Payload.new) : Body
    names = attachments.empty? ? nil : attachments.map(&.filename)
    compact(json(model: model, prompt: prompt, images: names)).merge(provider_options)
  end

  def video_url : String
    "videos"
  end

  def parse_video_job(response : CrystalLLM::Transport::Response, *, model : String?,
                      duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : CrystalLLM::VideoJob
    CrystalLLM::VideoJob.new(id: response.body["id"].as_s, protocol: self, model: model,
      status: response.body["status"]?.try(&.as_s?) || "pending", duration: duration, resolution: resolution)
  end

  def video_job_url(job : CrystalLLM::VideoJob) : String
    "videos/#{job.id}"
  end

  def parse_video_job_status(response : CrystalLLM::Transport::Response, *,
                             job : CrystalLLM::VideoJob) : CrystalLLM::VideoJob::State
    CrystalLLM::VideoJob::State.new(status: response.body["status"].as_s, raw: response.body)
  end

  def download_video(job : CrystalLLM::VideoJob) : CrystalLLM::Video
    CrystalLLM::Video.new(data: @connection.get("videos/#{job.id}/content", raw: true).body.as_s, model: job.model)
  end

  def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                            provider_options : Payload = Payload.new) : Body
    compact(json(model: model, input: input, voice: voice, format: format)).merge(provider_options)
  end

  def speech_url(*, model : String?) : String
    "speech"
  end

  def parse_speech_response(response : CrystalLLM::Transport::Response, *, model : String?, voice : String?,
                            format : String?) : CrystalLLM::Speech
    CrystalLLM::Speech.new(data: response.body_bytes, model: model, voice: voice, format: format || "mp3",
      mime_type: "audio/#{format || "mpeg"}")
  end

  def render_transcription_payload(file_part : CrystalLLM::Transport::Multipart::FilePart, *, model : String?,
                                   language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                   speaker_names : Array(String)? = nil,
                                   speaker_references : Array(CrystalLLM::Attachment)? = nil,
                                   provider_options : Payload = Payload.new, prompt : String? = nil,
                                   temperature : Float64? = nil) : Body
    form = CrystalLLM::Transport::Multipart::Form.new
    form["file"] = file_part
    {"model" => model, "language" => CrystalLLM::Transcription.language_field(language), "response_format" => format, "prompt" => prompt,
     "temperature" => temperature.try(&.to_s), "speakers" => speaker_names.try(&.join(",")),
     "references" => speaker_references.try(&.map(&.filename).join(","))}.each do |name, value|
      form[name] = value if value
    end
    provider_options.each { |name, value| form[name] = value.to_s }
    form
  end

  def transcription_url : String
    "transcriptions"
  end

  def parse_transcription_response(response : CrystalLLM::Transport::Response, *,
                                   model : String?) : CrystalLLM::Transcription
    CrystalLLM::Transcription.new(text: response.body["text"].as_s, model: model)
  end

  def render_ocr_payload(file : CrystalLLM::Attachment, *, model : String?, pages : Array(Int32)? = nil,
                         provider_options : Payload = Payload.new) : Body
    compact(json(model: model, document: file.filename, pages: pages)).merge(provider_options)
  end

  def ocr_url : String
    "ocr"
  end

  def parse_ocr_response(response : CrystalLLM::Transport::Response, *, model : String?) : CrystalLLM::OCR
    CrystalLLM::OCR.new(pages: response.body["pages"]?, model: response.body["model"]?.try(&.as_s?) || model)
  end

  def render_rerank_payload(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?,
                            top_n : Int32? = nil,
                            provider_options : Payload = Payload.new) : Payload
    compact(json(model: model, query: query, documents: documents, top_n: top_n)).merge(provider_options)
  end

  def rerank_url : String
    "rerank"
  end

  def parse_rerank_response(response : CrystalLLM::Transport::Response, *, model : String?,
                            documents : CrystalLLM::Rerank::Documents = [] of String) : CrystalLLM::Rerank
    CrystalLLM::Rerank.new(results: [] of CrystalLLM::Rerank::Result, model: "#{model}:#{documents.size}")
  end

  # Sends each question as its type.
  def render_judgment_payload(input : JSON::Any | String | Nil, *,
                              questions : Hash(String, CrystalLLM::Judge::Question), model : String?,
                              with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                              provider_options : Payload = Payload.new) : Payload
    names = attachments.empty? ? nil : attachments.map(&.filename)
    rendered = questions.transform_values(&.type)
    compact(json(model: model, input: input, questions: rendered, attachments: names)).merge(provider_options)
  end

  def judgment_url : String
    "judgments"
  end

  def parse_judgment_response(response : CrystalLLM::Transport::Response, *,
                              questions : Hash(String, CrystalLLM::Judge::Question)) : CrystalLLM::Judgment
    CrystalLLM::Judgment.new(answers: {} of String => CrystalLLM::Judgment::Answer,
      model: "#{response.body["model"].as_s}:#{questions.keys.join(",")}")
  end

  def render_tokenization_payload(text : String, *, model : String?) : Payload
    json(model: model, text: text)
  end

  def tokenization_url : String
    "tokenize"
  end

  def parse_tokenization_response(response : CrystalLLM::Transport::Response, *,
                                  model : String?) : CrystalLLM::Tokenization
    CrystalLLM::Tokenization.new(ids: response.body["ids"].as_a.map(&.as_i64), model: model)
  end

  def render_compaction_payload(messages : Array(CrystalLLM::Message)) : Payload
    json(model: @model.try(&.id), messages: messages.map(&.content))
  end

  def compaction_url : String
    "compact"
  end

  def parse_compaction_response(response : CrystalLLM::Transport::Response) : CrystalLLM::Message
    CrystalLLM::Message.new(role: "assistant", content: response.body["summary"].as_s, model: "fake-1",
      input_tokens: response.body["usage"]["input"].as_i64, output_tokens: response.body["usage"]["output"].as_i64)
  end

  def render_cache_payload(content : String?, *, model : String?, ttl : CrystalLLM::Message::CacheTTL? = nil,
                           instructions : String? = nil,
                           attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment) : Payload
    names = attachments.empty? ? nil : attachments.map(&.filename)
    compact(json(model: model, content: content, ttl: ttl.try { |value| CacheLifetime.render(value) },
      instructions: instructions, attachments: names))
  end

  def render_cache_update_payload(*, ttl : CrystalLLM::Message::CacheTTL?) : Payload
    json(ttl: ttl.try { |value| CacheLifetime.render(value) })
  end

  def caches_url : String
    "caches"
  end

  def cache_url(name : String) : String
    "caches/#{name}"
  end

  def parse_cache_response(data : JSON::Any) : CrystalLLM::CachedContent
    CrystalLLM::CachedContent.new(name: data["name"].as_s)
  end
end

# Opts into everything the base refuses by default: media in embeddings,
# image and video references, video extension, and streamed speech and
# transcription.
private class ProtocolSpecMedia < ProtocolSpecFull
  def embedding_media? : Bool
    true
  end

  def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                               task_type : String? = nil, title : String? = nil,
                               with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                               provider_options : Payload = Payload.new) : Payload
    names = attachments.empty? ? nil : attachments.map(&.filename)
    compact(json(model: model, input: text, dimensions: dimensions, task_type: task_type, title: title,
      media: names)).merge(provider_options)
  end

  def video_request_url(payload : Body) : String
    payload.is_a?(Payload) && payload.has_key?("images") ? "videos/from_images" : super
  end

  def video_extension_url : String
    "videos/extensions"
  end

  def render_video_extension_payload(prompt : String?, *, model : String?,
                                     extend source : CrystalLLM::Video | FileSource,
                                     provider_options : Payload = Payload.new) : Body
    attachment = video_extension_attachment(source)
    form = CrystalLLM::Transport::Multipart::Form.new
    form["model"] = model
    form["prompt"] = prompt
    form["video"] = CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new(attachment.content || ""),
      attachment.mime_type, attachment.filename)
    provider_options.each { |name, value| form[name] = CrystalLLM::Transport::Multipart.from_json(value) }
    form
  end

  def stream_speech(payload : Body, *, model : String?, voice : String?, format : String?,
                    &block : CrystalLLM::SpeechChunk ->) : CrystalLLM::Speech
    stream_speech_response("speech/stream", payload, model: model, voice: voice, format: format, &block)
  end

  def stream_transcription(payload : Body, *, model : String?,
                           &block : CrystalLLM::TranscriptionChunk ->) : CrystalLLM::Transcription
    text = @connection.post("transcriptions/stream", payload).body["text"].as_s
    text.split(' ').each { |word| block.call(CrystalLLM::TranscriptionChunk.new(type: "delta", delta: word)) }
    CrystalLLM::Transcription.new(text: text, model: model)
  end

  private def validate_paint_inputs!(*, with attachments : Array(CrystalLLM::Attachment)?,
                                     mask : CrystalLLM::Attachment?) : Nil
  end

  private def validate_animate_inputs!(*, with attachments : Array(CrystalLLM::Attachment)) : Nil
  end
end

# Reaches the private hooks whose defaults nothing else calls.
private class ProtocolSpecExposed < FakeLLM::Chat
  def file_reference_defaults(attachment : CrystalLLM::Attachment)
    {references: provider_file_references?, attachable: provider_file_attachable?(attachment),
     options: provider_file_upload_options(attachment), threshold: default_large_file_upload_threshold,
     auto_upload: auto_upload_large_files?}
  end

  def check_paint_inputs(references : Array(CrystalLLM::Attachment)?, mask : CrystalLLM::Attachment?) : Nil
    validate_paint_inputs!(with: references, mask: mask)
  end

  def check_animate_inputs(references : Array(CrystalLLM::Attachment)) : Nil
    validate_animate_inputs!(with: references)
  end

  def audio_part(file : FileSource) : CrystalLLM::Transport::Multipart::FilePart
    build_audio_file_part(file)
  end

  def read_completion(response : CrystalLLM::Transport::Response) : CrystalLLM::Message
    parse_completion_response(response)
  end

  def add_server_tools(payload : Payload, entries : Array(JSON::Any)) : Payload
    merge_server_tool_entries(payload, entries)
    payload
  end

  def searched(payload : Payload) : Payload
    apply_tool_search(payload)
  end

  def tool_headers(tool_headers : Headers, headers : Headers) : Headers
    merge_tool_headers(tool_headers, headers)
  end
end

# Reads the parameter a refusal names. The transport hands an error's body
# over as it arrived, so the protocol parses it.
# Reads its answer out of an "output" object, trusting that it is there.
private class ProtocolSpecNestedAnswer < FakeLLM::Chat
  def read_completion(response : CrystalLLM::Transport::Response) : CrystalLLM::Message
    parse_completion_response(response)
  end

  def parse_completion_body(data : JSON::Any, *, raw : CrystalLLM::Message::Raw?) : CrystalLLM::Message?
    CrystalLLM::Message.new(role: "assistant", content: data["output"]["message"]["content"].as_s)
  end
end

# Names *parsed* as the parameter of every rejected request.
private class ProtocolSpecRejects < FakeLLM::Chat
  property parsed : String | Symbol | Nil = nil

  def parse_unsupported_parameter(response : CrystalLLM::Transport::Response) : String | Symbol | Nil
    parsed
  end

  def rejection : CrystalLLM::Error
    response = CrystalLLM::Transport::Response.new(status: 400)
    unsupported_parameter_error(CrystalLLM::BadRequestError.new("Rejected", response: response))
  end
end

private class ProtocolSpecNamesParameter < FakeLLM::Chat
  def parse_unsupported_parameter(response : CrystalLLM::Transport::Response) : String?
    body = response.body
    body = JSON.parse(body.as_s) if body.as_s?
    error = body.as_h?.try(&.["error"]?).try(&.as_h?)
    return unless error && error["code"]?.try(&.as_s?) == "unsupported_parameter"

    error["param"]?.try(&.as_s?)
  rescue JSON::ParseException
    nil
  end
end

# Renders chat and nothing else.
private class ProtocolSpecRendersOnly < CrystalLLM::Protocol
  def render_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet, temperature : Float64?,
                     model : CrystalLLM::Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                     schema : Payload? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                     citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil) : Payload
    json(model: model.id, turns: messages.size)
  end
end

# Renders a compaction request and has nowhere to send it.
private class ProtocolSpecRendersCompaction < CrystalLLM::Protocol
  def render_compaction_payload(messages : Array(CrystalLLM::Message)) : Payload
    json(messages: messages.size)
  end
end

# Its caching takes a lifetime and no key.
private class ProtocolSpecKeylessCache < FakeLLM::Chat
  private def cache_option_names : Array(String)?
    %w[ttl]
  end
end

# Replaces an operation, and answers for it itself.
private class ProtocolSpecReplacesEmbed < CrystalLLM::Protocol
  def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
            title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : CrystalLLM::Embedding
    raise NotImplementedError.new("mine")
  end
end

# Wraps operations, forwarding everything to the base.
private class ProtocolSpecForwards < CrystalLLM::Protocol
  getter completions = 0

  def embed(text : EmbeddingInput, **options) : CrystalLLM::Embedding
    super(text, **options)
  end

  def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
    @completions += 1
    super(messages, **options)
  end
end

private class ProtocolSpecForwardingChat < FakeLLM::Chat
  getter completions = 0

  def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
    @completions += 1
    super(messages, **options)
  end
end

# Records what each step of `render` was handed, to show their order.
private class ProtocolSpecPipeline < FakeLLM::Chat
  # The payload as the last step before the hooks returned it.
  getter rendered : Payload? = nil

  def tool_search? : Bool
    true
  end

  def apply_end_user(payload : Payload, identifier : String) : Payload
    step(payload.merge({"user" => JSON::Any.new(identifier)}), "end_user")
  end

  def apply_compaction(payload : Payload, compaction : Payload) : Payload
    step(payload.merge({"context_management" => JSON::Any.new(compaction)}), "compaction")
  end

  def apply_compaction_headers(headers : Headers, compaction : Payload) : Headers
    headers.merge({"x-compaction" => "on"})
  end

  def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
    aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
    aliases["web_search"] = JSON.parse(%({"tool": {"type": "web_search"}, "payload": {"include": ["search.results"]},
      "headers": {"x-beta": "search-1", "x-caller": "tool"}})).as_h
    aliases
  end

  private def apply_tool_search(payload : Payload) : Payload
    @rendered = step(payload, "tool_search")
  end

  # Notes the step and the keys the payload had when it ran.
  private def step(payload : Payload, name : String) : Payload
    seen = payload["steps"]?.try(&.as_a) || [] of JSON::Any
    keys = (payload.keys - %w[model messages steps]).sort!.join(",")
    payload.merge({"steps" => JSON::Any.new(seen + [JSON::Any.new("#{name}(#{keys})")])})
  end
end

# A module that brings the batch operations, as a provider composes one.
private module ProtocolSpecBatchOperations
  def create_batch(requests : Array(CrystalLLM::Protocol::Payload)) : CrystalLLM::Protocol::Payload
    CrystalLLM::Protocol::Payload.new
  end
end

private class ProtocolSpecWithBatches < CrystalLLM::Protocol
  include ProtocolSpecBatchOperations
end

private class ProtocolSpecInheritsBatches < ProtocolSpecWithBatches
end

private class ProtocolSpecDefinesBatches < CrystalLLM::Protocol
  def create_batch(requests : Array(Payload)) : Payload
    Payload.new
  end
end

private alias Entry = CrystalLLM::Accounting::Usage::Entry

private def offline : FakeLLM::Provider
  FakeLLM::Provider.new(FakeLLM.config)
end

private def bare : FakeLLM::Bare
  FakeLLM::Bare.new(offline, FakeLLM.model)
end

private def no_messages : Array(CrystalLLM::Message)
  [] of CrystalLLM::Message
end

private def hi : Array(CrystalLLM::Message)
  [FakeLLM.user("Hi")]
end

private def io_attachment(content : String, filename : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename)
end

private def tool_call : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: "call_1", provider_call_id: "fc_1", name: "deploy")
end

private def body(request : TransportSpec::Request) : JSON::Any
  JSON.parse(request.body)
end

private def audio_reply(bytes : String) : FakeLLM::Reply
  FakeLLM::Reply.new(body: bytes, content_type: "audio/mpeg")
end

private def seam(name : String, &) : Nil
  expect_raises(NotImplementedError, "FakeLLM::Bare must implement ##{name}") { yield }
end

private def entries_of(result) : Array(Entry)
  result.crystal_llm_usage_entries
end

# Every operation of `UnsupportedOperations::OPERATIONS`, called on a
# protocol that defines no seam.
private UNSUPPORTED_CALLS = {
  "tool_approval_response" => ->(protocol : CrystalLLM::Protocol) { protocol.tool_approval_response(tool_call, approved: true); nil },
  "render"                 => ->(protocol : CrystalLLM::Protocol) { protocol.render(no_messages, tools: FakeLLM.tools, temperature: nil); nil },
  "count_tokens"           => ->(protocol : CrystalLLM::Protocol) { protocol.count_tokens(no_messages, tools: FakeLLM.tools); nil },
  "tokenize"               => ->(protocol : CrystalLLM::Protocol) { protocol.tokenize("hi", model: "x"); nil },
  "compact"                => ->(protocol : CrystalLLM::Protocol) { protocol.compact(no_messages); nil },
  "list_models"            => ->(protocol : CrystalLLM::Protocol) { protocol.list_models; nil },
  "embed"                  => ->(protocol : CrystalLLM::Protocol) { protocol.embed("hi", model: "x", dimensions: nil); nil },
  "moderate"               => ->(protocol : CrystalLLM::Protocol) { protocol.moderate("hi", model: "x"); nil },
  "paint"                  => ->(protocol : CrystalLLM::Protocol) { protocol.paint("a ruby", model: "x", size: nil); nil },
  "animate_later"          => ->(protocol : CrystalLLM::Protocol) { protocol.animate_later("a ruby", model: "x"); nil },
  "find_video_job"         => ->(protocol : CrystalLLM::Protocol) { protocol.find_video_job("id", model: "x"); nil },
  "refresh_video_job"      => ->(protocol : CrystalLLM::Protocol) {
    protocol.refresh_video_job(CrystalLLM::VideoJob.new(id: "id", protocol: protocol, model: "x")); nil
  },
  "compose"       => ->(protocol : CrystalLLM::Protocol) { protocol.compose("a jingle", model: "x"); nil },
  "speak"         => ->(protocol : CrystalLLM::Protocol) { protocol.speak("hi", model: "x", voice: nil, format: nil); nil },
  "transcribe"    => ->(protocol : CrystalLLM::Protocol) { protocol.transcribe(IO::Memory.new("a"), model: "x", language: nil); nil },
  "ocr"           => ->(protocol : CrystalLLM::Protocol) { protocol.ocr(IO::Memory.new("a"), model: "x"); nil },
  "rerank"        => ->(protocol : CrystalLLM::Protocol) { protocol.rerank("q", %w[a], model: "x"); nil },
  "judge"         => ->(protocol : CrystalLLM::Protocol) { protocol.judge("hi", questions: NO_QUESTIONS, model: "x"); nil },
  "cache_content" => ->(protocol : CrystalLLM::Protocol) { protocol.cache_content("text", model: "x"); nil },
  "find_cache"    => ->(protocol : CrystalLLM::Protocol) { protocol.find_cache("name"); nil },
  "delete_cache"  => ->(protocol : CrystalLLM::Protocol) { protocol.delete_cache("name"); nil },
  "extend_cache"  => ->(protocol : CrystalLLM::Protocol) { protocol.extend_cache("name", ttl: 60_i64); nil },
}

describe CrystalLLM::Protocol do
  before_each { FakeLLM.register }

  describe "#parse_completion_response" do
    it "raises CrystalLLM::Error for empty completion bodies" do
      protocol = ProtocolSpecExposed.new(offline)

      [nil, JSON.parse("{}"), JSON.parse("[]"), ""].each do |empty|
        error = expect_raises(CrystalLLM::Error, "Provider returned an empty response body") do
          protocol.read_completion(CrystalLLM::Transport::Response.new(status: 200, body: empty))
        end
        error.response.should_not be_nil
      end
    end

    it "passes non-empty bodies to the protocol parser, with the response as the message's raw" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: JSON.parse(%({"content": "hello"})))

      message = ProtocolSpecExposed.new(offline).read_completion(response)

      message.content.should eq("hello")
      message.raw.should be(response)
    end

    it "raises CrystalLLM::Error for a web page instead of a completion body" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: "<html>Sign in</html>")

      expect_raises(CrystalLLM::Error, "Provider returned an unreadable response body") do
        ProtocolSpecExposed.new(offline).read_completion(response)
      end
    end

    it "raises CrystalLLM::Error with the response when the protocol cannot read a hash body" do
      [%({"output": "busy"}), %({"output": {"message": {}}})].each do |body|
        response = CrystalLLM::Transport::Response.new(status: 200, body: JSON.parse(body))

        error = expect_raises(CrystalLLM::Error, "Provider returned an unreadable response body") do
          ProtocolSpecNestedAnswer.new(offline).read_completion(response)
        end
        error.response.should be(response)
      end
    end

    it "raises CrystalLLM::Error when the protocol finds no completion message in the body" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: JSON.parse(%({"empty": true})))

      expect_raises(CrystalLLM::Error, "Provider returned no completion message") do
        ProtocolSpecExposed.new(offline).read_completion(response)
      end
    end
  end

  describe "unsupported parameter errors" do
    it "names the field the provider rejected, and keeps its path" do
      protocol = ProtocolSpecRejects.new(offline)
      protocol.parsed = "top_k.value"

      error = protocol.rejection.as(CrystalLLM::UnsupportedParameterError)
      {error.parameter, error.request_field}.should eq({"top_k.value", "top_k.value"})
    end

    it "keeps a setting a protocol names directly, with no request field" do
      protocol = ProtocolSpecRejects.new(offline)
      protocol.parsed = :temperature

      error = protocol.rejection.as(CrystalLLM::UnsupportedParameterError)
      {error.parameter, error.request_field}.should eq({"temperature", nil})
    end
  end

  describe "abstract methods" do
    it "tells subclasses what they must implement" do
      seam("render_payload") { bare.render_payload(no_messages, tools: FakeLLM.tools, temperature: nil, model: FakeLLM.model) }
      seam("completion_url") { bare.completion_url }
      seam("parse_completion_body") { bare.parse_completion_body(JSON.parse("{}"), raw: nil) }
    end

    it "names every other seam the same way" do
      response = http_response(200, "{}")
      job = CrystalLLM::VideoJob.new(id: "job_1", protocol: bare)
      part = CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("a"), "audio/wav", "a.wav")
      file = io_attachment("a", "a.pdf")

      seam("stream_url") { bare.stream_url }
      seam("build_chunk") { bare.build_chunk(json_hash("{}")) }
      seam("render_tool_approval_response") { bare.render_tool_approval_response(tool_call, approved: true) }
      seam("models_url") { bare.models_url }
      seam("parse_list_models_response") { bare.parse_list_models_response(response, "fake") }
      seam("render_embedding_payload") { bare.render_embedding_payload("hi", model: "x", dimensions: nil) }
      seam("embedding_url") { bare.embedding_url(model: "x") }
      seam("parse_embedding_response") { bare.parse_embedding_response(response, model: "x", text: "hi") }
      seam("render_moderation_payload") { bare.render_moderation_payload("hi", model: "x") }
      seam("moderation_url") { bare.moderation_url }
      seam("parse_moderation_response") { bare.parse_moderation_response(response, model: "x") }
      seam("render_image_payload") { bare.render_image_payload("a ruby", model: "x", size: nil) }
      seam("images_url") { bare.images_url }
      seam("parse_image_response") { bare.parse_image_response(response, model: "x") }
      seam("parse_image_response") { bare.parse_image_responses(response, model: "x") }
      seam("render_video_payload") { bare.render_video_payload("a ruby", model: "x") }
      seam("video_url") { bare.video_url }
      seam("video_url") { bare.video_request_url(json_hash("{}")) }
      seam("video_url") { bare.video_extension_url }
      seam("parse_video_job") { bare.parse_video_job(response, model: "x") }
      seam("video_job_url") { bare.video_job_url(job) }
      seam("parse_video_job_status") { bare.parse_video_job_status(response, job: job) }
      seam("download_video") { bare.download_video(job) }
      seam("render_speech_payload") { bare.render_speech_payload("hi", model: "x", voice: nil, format: nil) }
      seam("speech_url") { bare.speech_url(model: "x") }
      seam("parse_speech_response") { bare.parse_speech_response(response, model: "x", voice: nil, format: nil) }
      seam("render_composition_payload") { bare.render_composition_payload("a beat", model: "x") }
      seam("composition_url") { bare.composition_url(model: "x") }
      seam("parse_composition_response") do
        bare.parse_composition_response(response, model: "x", duration: nil, format: nil)
      end
      seam("render_transcription_payload") { bare.render_transcription_payload(part, model: "x", language: nil) }
      seam("transcription_url") { bare.transcription_url }
      seam("parse_transcription_response") { bare.parse_transcription_response(response, model: "x") }
      seam("render_ocr_payload") { bare.render_ocr_payload(file, model: "x") }
      seam("ocr_url") { bare.ocr_url }
      seam("parse_ocr_response") { bare.parse_ocr_response(response, model: "x") }
      seam("render_rerank_payload") { bare.render_rerank_payload("q", %w[a], model: "x") }
      seam("rerank_url") { bare.rerank_url }
      seam("parse_rerank_response") { bare.parse_rerank_response(response, model: "x") }
      seam("render_judgment_payload") { bare.render_judgment_payload("hi", questions: NO_QUESTIONS, model: "x") }
      seam("judgment_url") { bare.judgment_url }
      seam("parse_judgment_response") { bare.parse_judgment_response(response, questions: NO_QUESTIONS) }
      seam("render_count_tokens_payload") do
        bare.render_count_tokens_payload(no_messages, tools: FakeLLM.tools, model: FakeLLM.model)
      end
      seam("count_tokens_url") { bare.count_tokens_url }
      seam("parse_count_tokens_response") { bare.parse_count_tokens_response(response) }
      seam("render_tokenization_payload") { bare.render_tokenization_payload("hi", model: "x") }
      seam("tokenization_url") { bare.tokenization_url }
      seam("parse_tokenization_response") { bare.parse_tokenization_response(response, model: "x") }
      seam("render_compaction_payload") { bare.render_compaction_payload(no_messages) }
      seam("compaction_url") { bare.compaction_url }
      seam("parse_compaction_response") { bare.parse_compaction_response(response) }
      seam("render_cache_payload") { bare.render_cache_payload("text", model: "x") }
      seam("render_cache_update_payload") { bare.render_cache_update_payload(ttl: 60_i64) }
      seam("caches_url") { bare.caches_url }
      seam("cache_url") { bare.cache_url("name") }
      seam("parse_cache_response") { bare.parse_cache_response(JSON.parse("{}")) }
      seam("render_embedding_payload") { bare.render_embedding("hi", model: "x") }
    end
  end

  describe "operations a protocol does not implement" do
    it "names the provider when a protocol renders chat but cannot send it" do
      renders = ProtocolSpecRendersOnly.new(offline, FakeLLM.model)

      renders.render(hi, tools: FakeLLM.tools, temperature: nil).should eq(json_hash(%({"model": "fake-1", "turns": 1})))
      expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
        renders.complete(no_messages, tools: FakeLLM.tools, temperature: nil)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
        renders.complete(no_messages, tools: FakeLLM.tools, temperature: nil, on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })
      end
    end

    it "names the provider and the operation instead of leaking NotImplementedError" do
      expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
        bare.render(no_messages, tools: FakeLLM.tools, temperature: nil)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
        bare.complete(no_messages, tools: FakeLLM.tools, temperature: nil)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support embeddings") do
        bare.embed("hi", model: "x", dimensions: nil)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support moderation") { bare.moderate("hi", model: "x") }
      expect_raises(CrystalLLM::Error, "Fake doesn't support image generation") do
        bare.paint("a ruby", model: "x", size: nil)
      end
    end

    CrystalLLM::Protocol::UnsupportedOperations::OPERATIONS.each do |operation, label|
      it "names #{label} when the seams of ##{operation} are missing" do
        error = expect_raises(CrystalLLM::Error) { UNSUPPORTED_CALLS[operation].call(bare) }

        error.message.should eq("Fake doesn't support #{label}")
        error.class.should eq(CrystalLLM::Error)
      end
    end

    it "calls every operation the table names" do
      UNSUPPORTED_CALLS.keys.sort!.should eq(CrystalLLM::Protocol::UnsupportedOperations::OPERATIONS.keys.sort)
    end

    it "leaves a subclass that replaces an operation to answer for itself" do
      expect_raises(NotImplementedError, "mine") do
        ProtocolSpecReplacesEmbed.new(offline).embed("hi", model: "x", dimensions: nil)
      end
    end

    it "keeps a subclass that calls super under the translation" do
      forwards = ProtocolSpecForwards.new(offline, FakeLLM.model)

      expect_raises(CrystalLLM::Error, "Fake doesn't support embeddings") do
        forwards.embed("hi", model: "x", dimensions: nil)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
        forwards.complete(no_messages, tools: FakeLLM.tools, temperature: nil)
      end
      forwards.completions.should eq(1)
    end

    it "does not claim chat is unsupported when a streaming block raises NotImplementedError" do
      FakeLLM.with_server(FakeLLM.chunks("Hel", "lo")) do |provider, _requests|
        on_chunk = ->(_chunk : CrystalLLM::Chunk) { raise NotImplementedError.new("from the caller") }

        expect_raises(NotImplementedError, "from the caller") do
          FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil,
            on_chunk: on_chunk)
        end
      end
    end

    it "does not claim an error the caller's streaming block raises" do
      FakeLLM.with_server(FakeLLM.chunks("Hel", "lo")) do |provider, _requests|
        raised = CrystalLLM::BadRequestError.new("from another request", response: http_response(400))
        on_chunk = ->(_chunk : CrystalLLM::Chunk) { raise raised }

        error = expect_raises(CrystalLLM::BadRequestError, "from another request") do
          FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil,
            on_chunk: on_chunk)
        end
        error.should be(raised)
        error.request_protocol.should be_nil
      end
    end

    it "needs a model to render a chat request" do
      expect_raises(ArgumentError, "FakeLLM::Chat was built without a model, which this request needs") do
        FakeLLM::Chat.new(offline).render(hi, tools: FakeLLM.tools, temperature: nil)
      end
    end
  end

  describe "#embed" do
    it "raises when the provider returns fewer embeddings than texts" do
      FakeLLM.with_server(FakeLLM.json({vectors: [[0.1]], usage: {input: 3}})) do |provider, _requests|
        error = expect_raises(CrystalLLM::Error, "Expected 3 embeddings, got 1") do
          FakeLLM::Chat.new(provider).embed(%w[Ruby Python JavaScript], model: "fake-embed", dimensions: nil)
        end
        error.response.try(&.status).should eq(200)
      end
    end

    it "returns one embedding per text" do
      FakeLLM.with_server(FakeLLM.json({vectors: [[0.1], [0.2]]})) do |provider, requests|
        embedding = FakeLLM::Chat.new(provider).embed(%w[Ruby Python], model: "fake-embed", dimensions: 2,
          provider_options: json_hash(%({"encoding": "float"})))

        embedding.vectors.should eq([[0.1], [0.2]])
        embedding.model.should eq("fake-embed")
        requests.first.resource.should eq("/v1/embeddings")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-embed", "input": ["Ruby", "Python"], "dimensions": 2, "encoding": "float"})))
      end
    end

    it "returns the vector for a single text, and accounts for the request" do
      FakeLLM.with_server(FakeLLM.json({vectors: [[0.1]]})) do |provider, _requests|
        embedding = FakeLLM::Chat.new(provider, FakeLLM.model("fake-embed")).embed("Ruby", model: "fake-embed",
          dimensions: nil)

        embedding.vectors.should eq([[0.1]])
        entries_of(embedding).map { |entry| {entry.operation, entry.provider, entry.model, entry.status} }
          .should eq([{"embedding", "fake", "fake-embed", "succeeded"}])
      end
    end

    it "refuses attachments unless the protocol embeds media" do
      FakeLLM.with_server(FakeLLM.json({vectors: [[0.1]]})) do |provider, requests|
        expect_raises(CrystalLLM::UnsupportedAttachmentError, "Unsupported attachment type: image/png") do
          FakeLLM::Chat.new(provider).embed("Ruby", model: "fake-embed", dimensions: nil,
            with: io_attachment("png", "ruby.png"))
        end
        requests.should be_empty
        FakeLLM::Chat.new(provider).embedding_media?.should be_false
      end
    end

    it "hands the attachments to a protocol that embeds media, and does not count them against the texts" do
      FakeLLM.with_server(FakeLLM.json({vectors: [[0.1]]})) do |provider, requests|
        embedding = ProtocolSpecMedia.new(provider).embed(%w[Ruby Python], model: "fake-embed", dimensions: nil,
          task_type: "retrieval", title: "Gems", with: [io_attachment("png", "ruby.png")])

        embedding.vectors.should eq([[0.1]])
        body(requests.first).should eq(JSON.parse(%({"model": "fake-embed", "input": ["Ruby", "Python"],
          "task_type": "retrieval", "title": "Gems", "media": ["ruby.png"]})))
      end
    end

    it "renders an embedding request without sending it" do
      FakeLLM::Chat.new(offline).render_embedding("Ruby", model: "fake-embed", dimensions: 8)
        .should eq(json_hash(%({"model": "fake-embed", "input": "Ruby", "dimensions": 8})))
    end
  end

  describe "provider file defaults" do
    it "never uploads attachments on its own" do
      defaults = ProtocolSpecExposed.new(offline).file_reference_defaults(io_attachment("pdf", "a.pdf"))

      defaults[:references].should be_false
      defaults[:attachable].should be_false
      defaults[:options].should be_empty
      defaults[:threshold].should eq(Float64::INFINITY)
      defaults[:auto_upload].should be_false
    end
  end

  describe "#validate_paint_inputs!" do
    it "accepts a plain prompt" do
      ProtocolSpecExposed.new(offline).check_paint_inputs(nil, nil).should be_nil
    end

    it "refuses image references the protocol cannot send" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image reference/) do
        ProtocolSpecExposed.new(offline).check_paint_inputs([io_attachment("png", "ref.png")], nil)
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image reference/) do
        ProtocolSpecExposed.new(offline).check_paint_inputs(nil, io_attachment("png", "mask.png"))
      end
    end
  end

  describe "#validate_animate_inputs!" do
    it "accepts a prompt alone and refuses reference images" do
      ProtocolSpecExposed.new(offline).check_animate_inputs([] of CrystalLLM::Attachment).should be_nil
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /video reference image/) do
        ProtocolSpecExposed.new(offline).check_animate_inputs([io_attachment("png", "ref.png")])
      end
    end
  end
end

# Ports spec/ruby_llm/protocol_contract_spec.rb @ ruby_llm 2.3.0.
#
# Each provider operation is served by a trio of wire seams the Protocol base
# leaves abstract: render_* serializes the request, *_url names the endpoint,
# and parse_* reads the response. A protocol must implement chat, and must
# implement every other operation it supports as a complete trio rather than
# a partial one.
private CONTRACT_OPERATIONS = {
  "chat"           => %w[render_payload completion_url parse_completion_body],
  "model listing"  => %w[models_url parse_list_models_response],
  "embeddings"     => %w[render_embedding_payload embedding_url parse_embedding_response],
  "moderation"     => %w[render_moderation_payload moderation_url parse_moderation_response],
  "image"          => %w[render_image_payload images_url parse_image_response],
  "video"          => %w[render_video_payload video_url parse_video_job video_job_url parse_video_job_status download_video],
  "speech"         => %w[render_speech_payload speech_url parse_speech_response],
  "transcription"  => %w[render_transcription_payload transcription_url parse_transcription_response],
  "ocr"            => %w[render_ocr_payload ocr_url parse_ocr_response],
  "token counting" => %w[render_count_tokens_payload count_tokens_url parse_count_tokens_response],
}

# The seams *type* or an ancestor below Protocol defines.
private macro overridden_seams(type)
  {% names = [] of String %}
  {% for ancestor in [type.resolve] + type.resolve.ancestors %}
    {% if ancestor != CrystalLLM::Protocol && ancestor < CrystalLLM::Protocol %}
      {% for method in ancestor.methods %}
        {% names << method.name.stringify %}
      {% end %}
    {% end %}
  {% end %}
  {{ names.uniq }} of String
end

# The types between each protocol and Protocol, modules included, that define
# *parse_completion_response* themselves.
private macro completion_response_overrides
  {% names = [] of Nil %}
  {% for type in CrystalLLM::Protocol.all_subclasses %}
    {% for owner in [type] + type.ancestors %}
      {% if owner.class? ? owner < CrystalLLM::Protocol : !CrystalLLM::Protocol.ancestors.includes?(owner) %}
        {% names << owner.name.stringify if owner.methods.any? { |method| method.name == "parse_completion_response" } %}
      {% end %}
    {% end %}
  {% end %}
  {{ names.uniq }} of String
end

private CONTRACT_FAMILIES = {
  "FakeLLM::Chat"    => overridden_seams(FakeLLM::Chat),
  "ProtocolSpecFull" => overridden_seams(ProtocolSpecFull),
}

describe CrystalLLM::Protocol do
  it "owns completion response parsing for every chat protocol" do
    completion_response_overrides.should be_empty
  end

  CONTRACT_FAMILIES.each do |family, defined|
    describe family do
      it "implements the chat seams" do
        (CONTRACT_OPERATIONS["chat"] - defined).should be_empty
      end

      CONTRACT_OPERATIONS.reject("chat").each do |operation, seams|
        it "implements #{operation} completely or not at all" do
          done = seams & defined
          missing = seams - done

          (done.empty? || missing.empty?).should be_true,
            "#{family} partially implements #{operation}: has #{done.join(", ")}, missing #{missing.join(", ")}"
        end
      end
    end
  end

  it "finds the seams a protocol leaves out" do
    overridden_seams(FakeLLM::Bare).should be_empty
    (CONTRACT_OPERATIONS["speech"] & CONTRACT_FAMILIES["FakeLLM::Chat"]).should be_empty
    (CONTRACT_OPERATIONS.values.flatten - CONTRACT_FAMILIES["ProtocolSpecFull"]).should be_empty
  end
end

# What follows has no counterpart in ruby_llm's specs: it calls every
# operation and every hook default of the base, which Crystal only
# type-checks once something calls them.
describe CrystalLLM::Protocol do
  before_each { FakeLLM.register }

  describe "#initialize" do
    it "borrows the provider's configuration and connection" do
      provider = offline
      protocol = FakeLLM::Chat.new(provider, FakeLLM.model)

      protocol.provider.should be(provider)
      protocol.config.should be(provider.config)
      protocol.connection.should be(provider.connection)
      protocol.model.try(&.id).should eq("fake-1")
      protocol.slug.should eq("fake")
      FakeLLM::Chat.new(provider).model.should be_nil
    end
  end

  describe "payload helpers" do
    it "builds a payload from keyword arguments, keeping nils until compact drops them" do
      protocol = bare
      payload = protocol.json(model: "fake-1", stream: true, count: 3, ratio: 0.5, missing: nil,
        nested: {kind: :text, list: [1, "two", nil]})

      payload.should eq(json_hash(%({"model": "fake-1", "stream": true, "count": 3, "ratio": 0.5, "missing": null,
        "nested": {"kind": "text", "list": [1, "two", null]}})))
      protocol.compact(payload).keys.should eq(%w[model stream count ratio nested])
      payload.has_key?("missing").should be_true
    end

    it "converts one value to JSON" do
      bare.json_value({name: "lookup", tags: %w[a b]}).should eq(JSON.parse(%({"name": "lookup", "tags": ["a", "b"]})))
      bare.json_value(nil).should eq(JSON::Any.new(nil))
      bare.json_value(7).should eq(JSON::Any.new(7_i64))
    end
  end

  describe ".batches?" do
    it "is false for a protocol that does not define create_batch" do
      CrystalLLM::Protocol.batches?.should be_false
      FakeLLM::Bare.batches?.should be_false
      FakeLLM::Chat.batches?.should be_false
    end

    it "is true for a protocol that defines create_batch, itself or through a module or a parent" do
      ProtocolSpecWithBatches.batches?.should be_true
      ProtocolSpecInheritsBatches.batches?.should be_true
      ProtocolSpecDefinesBatches.batches?.should be_true
    end

    it "is true for the protocol a provider composes with a batch module" do
      FakeLLM::Provider.protocols["chat"].batches?.should be_true
      FakeLLM::Provider.protocols["bare"].batches?.should be_false
      FakeLLM::Provider.protocols["files"].batches?.should be_false
    end
  end

  describe ".parse_answer_text and .parse_web_sources" do
    it "find nothing by default" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Done.",
        raw_content: JSON.parse(%({"answer": "Done."})))

      FakeLLM::Bare.parse_answer_text(message).should be_nil
      FakeLLM::Bare.parse_web_sources(message).should be_empty
      CrystalLLM::Protocol.parse_answer_text(message).should be_nil
    end

    it "are answered by the protocols that have them" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Done.",
        raw_content: JSON.parse(%({"answer": "Done."})))

      FakeLLM::Chat.parse_answer_text(message).should eq("Done.")
      FakeLLM::Chat.parse_web_sources(message).should be_empty
    end
  end

  describe "#reject_options" do
    it "accepts everything by default" do
      bare.rejected_options("paint").should be_empty
      bare.reject_options("paint", count: 2, mask: "mask.png").should be_nil
    end

    it "raises for an option the wire format cannot carry" do
      files = FakeLLM::Files.new(offline)

      expect_raises(ArgumentError, "Fake upload does not accept uri") do
        files.reject_options("upload", purpose: "user_data", uri: "gs://bucket/file")
      end
      expect_raises(ArgumentError, "Fake upload does not accept uri") do
        files.reject_options(:upload, uri: "gs://bucket/file")
      end
    end

    it "ignores an option that was not given, and other operations" do
      files = FakeLLM::Files.new(offline)

      files.reject_options("upload", purpose: "user_data", uri: nil).should be_nil
      files.reject_options("paint", uri: "gs://bucket/file").should be_nil
    end
  end

  describe "#tool_approval_response" do
    it "answers an approval with a tool message carrying the provider's form" do
      message = FakeLLM::Chat.new(offline).tool_approval_response(tool_call, approved: true)

      message.role.should eq("tool")
      message.content.should eq("Approved")
      message.tool_call_id.should eq("call_1")
      message.provider_call_id.should eq("fc_1")
      message.raw_content.should eq(JSON.parse(%({"type": "approval", "id": "fc_1", "approved": true, "note": null})))
    end

    it "answers a denial with the note, or Denied" do
      protocol = FakeLLM::Chat.new(offline)

      protocol.tool_approval_response(tool_call, approved: false, note: "Not today").content.should eq("Not today")
      protocol.tool_approval_response(tool_call, approved: false).content.should eq("Denied")
      protocol.tool_approval_response(tool_call, approved: true, note: "Fine").content.should eq("Approved")
    end
  end

  describe "#render" do
    it "renders the request the seam builds, with every option it was given" do
      thinking = CrystalLLM::Thinking::Config.new(effort: "high")
      payload = FakeLLM::Chat.new(offline, FakeLLM.model).render(hi,
        tools: FakeLLM.tools(FakeLLM::Tool.new("lookup")), temperature: 0.2, max_output_tokens: 64_i64,
        schema: json_hash(%({"type": "object"})), thinking: thinking, stream: true,
        caching: json_hash(%({"ttl": "5m"})), tool_prefs: json_hash(%({"choice": "required", "calls": null})))

      payload.should eq(json_hash(<<-JSON))
        {"model": "fake-1", "messages": [{"role": "user", "content": "Hi"}], "stream": true, "tools": ["lookup"],
         "temperature": 0.2, "max_output_tokens": 64, "schema": {"type": "object"}, "thinking": "high",
         "tool_choice": "required", "caching": {"ttl": "5m"}}
        JSON
    end

    it "applies the safety identifier, compaction, provider options, provider tools, and tool search, in that order" do
      protocol = ProtocolSpecPipeline.new(offline, FakeLLM.model)
      payload = protocol.render(hi, tools: FakeLLM.tools, temperature: nil, end_user: "user-1",
        compaction: json_hash(%({"type": "compaction", "keep": 1})),
        provider_options: json_hash(%({"user": "from-options", "tools": ["from_options"],
          "context_management": {"keep": 2}, "extra": {"a": 1}})),
        provider_tools: CrystalLLM::Tools::ProviderTools.normalize([:web_search, json_hash(%({"type": "custom"}))]))

      payload["steps"].should eq(JSON.parse(
        %(["end_user(user)", "compaction(context_management,user)",
           "tool_search(context_management,extra,include,tools,user)"])))
      payload["user"].should eq(JSON::Any.new("from-options"))
      payload["context_management"].should eq(JSON.parse(%({"type": "compaction", "keep": 2})))
      payload["extra"].should eq(JSON.parse(%({"a": 1})))
      payload["tools"].should eq(JSON.parse(%(["from_options", {"type": "web_search"}, {"type": "custom"}])))
      payload["include"].should eq(JSON.parse(%(["search.results"])))
      protocol.tool_search?.should be_true
    end

    it "skips the steps the request does not ask for" do
      protocol = ProtocolSpecPipeline.new(offline, FakeLLM.model)

      protocol.render(hi, tools: FakeLLM.tools, temperature: nil)["steps"].should eq(JSON.parse(%(["tool_search()"])))
    end

    it "adds provider tools after the function tools" do
      payload = ProtocolSpecPipeline.new(offline, FakeLLM.model).render(hi,
        tools: FakeLLM.tools(FakeLLM::Tool.new("lookup")), temperature: nil,
        provider_tools: CrystalLLM::Tools::ProviderTools.normalize([] of String, {web_search: {max_uses: 2}}))

      payload["tools"].should eq(JSON.parse(%(["lookup", {"type": "web_search", "max_uses": 2}])))
    end

    it "raises for provider tools on a protocol without an alias table" do
      message = "Fake has no provider-tool support through CrystalLLM yet. " \
                "Request options in the provider vocabulary can be set with with_provider_options."
      renders = ProtocolSpecRendersOnly.new(offline, FakeLLM.model)
      entries = CrystalLLM::Tools::ProviderTools.normalize([:web_search])

      renders.server_tool_aliases.should be_nil
      expect_raises(CrystalLLM::UnsupportedServerToolError, message) do
        renders.render(hi, tools: FakeLLM.tools, temperature: nil, provider_tools: entries)
      end
      expect_raises(CrystalLLM::UnsupportedServerToolError, message) do
        renders.complete(hi, tools: FakeLLM.tools, temperature: nil, provider_tools: entries)
      end
    end

    it "raises for an alias the protocol does not know" do
      expect_raises(CrystalLLM::UnsupportedServerToolError, "Fake has no server tool alias :browser. Known aliases: :web_search.") do
        FakeLLM::Chat.new(offline, FakeLLM.model).render(hi, tools: FakeLLM.tools, temperature: nil,
          provider_tools: CrystalLLM::Tools::ProviderTools.normalize([:browser]))
      end
    end

    it "runs the before_request hooks in order, on a copy of the payload" do
      protocol = ProtocolSpecPipeline.new(offline, FakeLLM.model)
      seen = [] of String
      first = ->(payload : CrystalLLM::Protocol::Payload) do
        seen << payload["steps"].to_json
        payload["messages"].as_a.clear
        payload["hooked"] = JSON::Any.new("first")
        nil
      end
      second = ->(payload : CrystalLLM::Protocol::Payload) do
        seen << payload["hooked"].as_s
        payload["hooked"] = JSON::Any.new("second")
        nil
      end

      payload = protocol.render(hi, tools: FakeLLM.tools, temperature: nil, before_request: [first, second])
      rendered = protocol.rendered.not_nil!

      seen.should eq([%(["tool_search()"]), "first"])
      payload["hooked"].should eq(JSON::Any.new("second"))
      payload["messages"].as_a.should be_empty
      payload.should_not be(rendered)
      rendered.has_key?("hooked").should be_false
      rendered["messages"].as_a.size.should eq(1)
    end

    it "returns the rendered payload itself when there are no hooks" do
      protocol = ProtocolSpecPipeline.new(offline, FakeLLM.model)

      protocol.render(hi, tools: FakeLLM.tools, temperature: nil).should be(protocol.rendered)
    end

    it "drops a safety identifier and compaction options the protocol has no field for, with a debug log" do
      renders = ProtocolSpecRendersOnly.new(offline, FakeLLM.model)
      payload = nil

      log = capture_log do
        payload = renders.render(hi, tools: FakeLLM.tools, temperature: nil, end_user: "user-1",
          compaction: json_hash(%({"threshold": 1000})))
      end

      payload.should eq(json_hash(%({"model": "fake-1", "turns": 1})))
      log.should contain("Fake has no safety identifier parameter, dropping user-1")
      log.should contain(%(Fake has no context compaction parameter, dropping {"threshold":1000}))
    end

    it "leaves the hooks that take part in it alone by default" do
      protocol = ProtocolSpecExposed.new(offline)
      headers = {"x-caller" => "1"}
      payload = json_hash(%({"model": "fake-1"}))

      protocol.tool_search?.should be_false
      protocol.apply_compaction_headers(headers, json_hash("{}")).should be(headers)
      protocol.searched(payload).should be(payload)
      protocol.parse_unsupported_parameter(http_response(400, "{}")).should be_nil
    end
  end

  describe "#merge_server_tool_entries" do
    it "appends to the tools the payload has, whatever shape they are in" do
      protocol = ProtocolSpecExposed.new(offline)
      entries = [JSON.parse(%({"type": "web_search"}))]

      protocol.add_server_tools(json_hash(%({"model": "m"})), entries)["tools"]
        .should eq(JSON.parse(%([{"type": "web_search"}])))
      protocol.add_server_tools(json_hash(%({"tools": ["lookup"]})), entries)["tools"]
        .should eq(JSON.parse(%(["lookup", {"type": "web_search"}])))
      protocol.add_server_tools(json_hash(%({"tools": {"name": "lookup"}})), entries)["tools"]
        .should eq(JSON.parse(%([{"name": "lookup"}, {"type": "web_search"}])))
      protocol.add_server_tools(json_hash(%({"tools": null})), entries)["tools"]
        .should eq(JSON.parse(%([{"type": "web_search"}])))
    end
  end

  describe "#complete" do
    it "posts the rendered payload and returns the message, with the attempt's usage and cost" do
      FakeLLM.with_server(FakeLLM.message("Hello", input: 3, output: 5)) do |provider, requests|
        recorded = [] of Entry
        recorder = ->(entry : Entry) { recorded << entry; nil }

        message = FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: 0.5,
          headers: {"x-caller" => "1"}, usage_recorder: recorder)

        message.content.should eq("Hello")
        requests.size.should eq(1)
        requests.first.resource.should eq("/v1/chat")
        requests.first.headers["x-caller"].should eq("1")
        requests.first.headers["Authorization"].should eq("Bearer fake-key")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-1", "messages": [{"role": "user", "content": "Hi"}], "temperature": 0.5})))

        entries = entries_of(message)
        entries.size.should eq(1)
        entry = entries.first
        {entry.operation, entry.provider, entry.model, entry.status}.should eq({"chat", "fake", "fake-1", "succeeded"})
        entry.succeeded?.should be_true
        {entry.tokens.input, entry.tokens.output}.should eq({3_i64, 5_i64})
        entry.cost.total.not_nil!.should be_close(13.0e-6, 1e-12)
        entry.message.should be(message)
        message.cost.total.not_nil!.should be_close(13.0e-6, 1e-12)
        recorded.size.should eq(1)
        recorded.first.should be(entry)
      end
    end

    it "records a refused attempt as failed" do
      FakeLLM.with_server(FakeLLM.error(400, "Invalid request")) do |provider, _requests|
        recorded = [] of Entry
        recorder = ->(entry : Entry) { recorded << entry; nil }

        expect_raises(CrystalLLM::BadRequestError, "Invalid request") do
          FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil,
            usage_recorder: recorder)
        end

        recorded.map { |entry| {entry.operation, entry.status} }.should eq([{"chat", "failed"}])
        recorded.first.failed?.should be_true
      end
    end

    it "records every attempt of a request that was retried" do
      FakeLLM.with_server(FakeLLM.error(500, "Overloaded"), FakeLLM.message("Hello")) do |provider, requests|
        recorded = [] of Entry
        recorder = ->(entry : Entry) { recorded << entry; nil }

        message = FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil,
          usage_recorder: recorder)

        requests.size.should eq(2)
        recorded.map(&.status).should eq(%w[failed succeeded])
        entries_of(message).map(&.status).should eq(%w[failed succeeded])
      end
    end

    it "claims the error of a refused request, with the payload it sent" do
      FakeLLM.with_server(FakeLLM.error(400, "Invalid request")) do |provider, _requests|
        protocol = FakeLLM::Chat.new(provider, FakeLLM.model)

        error = expect_raises(CrystalLLM::BadRequestError) do
          protocol.complete(hi, tools: FakeLLM.tools, temperature: nil)
        end

        error.request_protocol.should be(protocol)
        error.request_payload.should eq(
          json_hash(%({"model": "fake-1", "messages": [{"role": "user", "content": "Hi"}]})))
      end
    end

    it "does not claim an error that answers no request" do
      config = FakeLLM.config("http://127.0.0.1:#{TransportSpec.closed_port}/v1")
      config.max_retries = 0
      protocol = FakeLLM::Chat.new(FakeLLM::Provider.new(config), FakeLLM.model)

      error = expect_raises(CrystalLLM::Error) { protocol.complete(hi, tools: FakeLLM.tools, temperature: nil) }

      error.response.should be_nil
      error.request_protocol.should be_nil
      error.request_payload.should be_nil
      error.request_shape.should be_nil
    end

    it "raises UnsupportedParameterError for a parameter the model does not take" do
      reply = FakeLLM.error(400, "Unsupported parameter: temperature", code: "unsupported_parameter",
        param: "temperature")
      FakeLLM.with_server(reply) do |provider, _requests|
        protocol = ProtocolSpecNamesParameter.new(provider, FakeLLM.model)

        error = expect_raises(CrystalLLM::UnsupportedParameterError) do
          protocol.complete(hi, tools: FakeLLM.tools, temperature: 0.5)
        end

        error.parameter.should eq("temperature")
        error.message.to_s.should contain("Unsupported parameter: temperature")
        error.response.try(&.status).should eq(400)
        error.error_code.should eq("unsupported_parameter")
        error.request_protocol.should be(protocol)
        error.request_payload.not_nil!["temperature"].should eq(JSON::Any.new(0.5))
      end
    end

    it "leaves any other refusal as it is" do
      FakeLLM.with_server(FakeLLM.error(400, "Invalid request", code: "invalid", param: "temperature"),
        FakeLLM.error(422, "Unprocessable", code: "unsupported_parameter", param: "temperature")) do |provider, _requests|
        protocol = ProtocolSpecNamesParameter.new(provider, FakeLLM.model)

        2.times do
          error = expect_raises(CrystalLLM::Error) { protocol.complete(hi, tools: FakeLLM.tools, temperature: 0.5) }
          error.should_not be_a(CrystalLLM::UnsupportedParameterError)
        end
      end
    end

    it "raises for an empty response body" do
      FakeLLM.with_server(FakeLLM.json("{}")) do |provider, _requests|
        error = expect_raises(CrystalLLM::Error, "Provider returned an empty response body") do
          FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil)
        end
        error.response.try(&.status).should eq(200)
        error.request_protocol.should_not be_nil
      end
    end

    it "raises when the body holds no completion message" do
      FakeLLM.with_server(FakeLLM.json({empty: true})) do |provider, _requests|
        expect_raises(CrystalLLM::Error, "Provider returned no completion message") do
          FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil)
        end
      end
    end

    it "sends the headers of provider tools and compaction, under the caller's own" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, requests|
        ProtocolSpecPipeline.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil,
          headers: {"x-caller" => "caller"}, compaction: json_hash(%({"type": "compaction"})),
          provider_tools: CrystalLLM::Tools::ProviderTools.normalize([:web_search]))

        headers = requests.first.headers
        headers["x-beta"].should eq("search-1")
        headers["x-caller"].should eq("caller")
        headers["x-compaction"].should eq("on")
        body(requests.first)["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
      end
    end

    it "merges tool headers under the caller's" do
      ProtocolSpecExposed.new(offline).tool_headers({"x-beta" => "tool", "x-tool" => "1"}, {"x-beta" => "caller"})
        .should eq({"x-beta" => "caller", "x-tool" => "1"})
    end

    it "streams when given on_chunk, and returns the assembled message" do
      FakeLLM.with_server(FakeLLM.chunks("Hel", "lo", input: 4, output: 2)) do |provider, requests|
        texts = [] of String?
        on_chunk = ->(chunk : CrystalLLM::Chunk) { texts << chunk.content; nil }

        message = FakeLLM::Chat.new(provider, FakeLLM.model).complete(hi, tools: FakeLLM.tools, temperature: nil,
          on_chunk: on_chunk)

        message.content.should eq("Hello")
        texts.compact.should eq(%w[Hel lo])
        body(requests.first)["stream"].should eq(JSON::Any.new(true))
        entries_of(message).map(&.status).should eq(["succeeded"])
        entries_of(message).first.tokens.input.should eq(4)
      end
    end

    it "lets a subclass wrap the call and forward everything" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, _requests|
        protocol = ProtocolSpecForwardingChat.new(provider, FakeLLM.model)

        protocol.complete(hi, tools: FakeLLM.tools, temperature: nil).content.should eq("Hello")
        protocol.completions.should eq(1)
      end
    end
  end

  describe "#complete_request" do
    it "sends a payload that was rendered earlier" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, requests|
        protocol = FakeLLM::Chat.new(provider, FakeLLM.model)
        payload = protocol.render(hi, tools: FakeLLM.tools, temperature: nil)

        protocol.complete_request(payload, {"x-caller" => "1"}).content.should eq("Hello")
        body(requests.first).should eq(JSON::Any.new(payload))
        requests.first.headers["x-caller"].should eq("1")
      end
    end
  end

  describe "#fallback_caching" do
    it "leaves out the options the wire format cannot express, keeping an explicit id" do
      caching = json_hash(%({"ttl": "1h", "key": "tenant", "scope": "org", "breakpoints": 2, "id": "cache_1"}))
      kept = nil

      log = capture_log { kept = FakeLLM::Chat.new(offline).fallback_caching(caching) }

      kept.should eq(json_hash(%({"ttl": "1h", "key": "tenant", "id": "cache_1"})))
      caching.size.should eq(5)
      log.should contain(
        "CrystalLLM left out :scope, :breakpoints from caching on a fallback to Fake, which has no use for it")
    end

    it "returns the options themselves when it can express them all" do
      caching = json_hash(%({"ttl": "1h", "id": "cache_1"}))

      FakeLLM::Chat.new(offline).fallback_caching(caching).should be(caching)
    end

    it "returns the options themselves for a protocol that ignores what it has no use for" do
      caching = json_hash(%({"ttl": "1h", "scope": "org"}))

      bare.fallback_caching(caching).should be(caching)
    end
  end

  describe "#cache_key?" do
    it "says whether the wire format takes a cache key" do
      FakeLLM::Chat.new(offline).cache_key?.should be_true
      ProtocolSpecKeylessCache.new(offline).cache_key?.should be_false
      bare.cache_key?.should be_false
    end
  end

  describe "#count_tokens" do
    it "posts the rendered request and reads the count" do
      FakeLLM.with_server(FakeLLM.json({tokens: 42})) do |provider, requests|
        count = FakeLLM::Chat.new(provider, FakeLLM.model).count_tokens(hi,
          tools: FakeLLM.tools(FakeLLM::Tool.new("lookup")))

        count.should eq(42)
        requests.first.resource.should eq("/v1/count_tokens")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-1", "messages": [{"role": "user", "content": "Hi"}], "tools": ["lookup"]})))
      end
    end

    it "claims the error of a refused count" do
      FakeLLM.with_server(FakeLLM.error(400, "Invalid request")) do |provider, _requests|
        protocol = FakeLLM::Chat.new(provider, FakeLLM.model)

        error = expect_raises(CrystalLLM::BadRequestError) { protocol.count_tokens(hi, tools: FakeLLM.tools) }

        error.request_protocol.should be(protocol)
        error.request_payload.not_nil!.keys.should eq(%w[model messages tools])
      end
    end
  end

  describe "#list_models" do
    it "reads the models the provider lists" do
      FakeLLM.with_server(FakeLLM.json({data: [{id: "fake-1"}, {id: "fake-2"}]})) do |provider, requests|
        models = FakeLLM::Chat.new(provider).list_models

        models.map(&.id).should eq(%w[fake-1 fake-2])
        models.map(&.provider).uniq.should eq(["fake"])
        {requests.first.method, requests.first.resource}.should eq({"GET", "/v1/models"})
      end
    end
  end

  describe "#tokenize" do
    it "posts the text and reads the token ids" do
      FakeLLM.with_server(FakeLLM.json({ids: [1, 2, 3]})) do |provider, requests|
        tokenization = ProtocolSpecFull.new(provider).tokenize("Hello there", model: "fake-1")

        tokenization.ids.should eq([1_i64, 2_i64, 3_i64])
        tokenization.model.should eq("fake-1")
        requests.first.resource.should eq("/v1/tokenize")
        body(requests.first).should eq(JSON.parse(%({"model": "fake-1", "text": "Hello there"})))
      end
    end
  end

  describe "#compact" do
    it "posts the messages and returns the provider's summary, accounting for the request" do
      FakeLLM.with_server(FakeLLM.json({summary: "They said hi.", usage: {input: 9, output: 4}})) do |provider, requests|
        recorded = [] of Entry
        hook = ->(payload : CrystalLLM::Protocol::Payload) { payload["hooked"] = JSON::Any.new(true); nil }

        message = ProtocolSpecFull.new(provider, FakeLLM.model).compact(hi, headers: {"x-extra" => "1"},
          before_request: [hook], usage_recorder: ->(entry : Entry) { recorded << entry; nil })

        message.content.should eq("They said hi.")
        requests.first.resource.should eq("/v1/compact")
        requests.first.headers["x-extra"].should eq("1")
        requests.first.headers["Authorization"].should eq("Bearer fake-key")
        body(requests.first).should eq(JSON.parse(%({"model": "fake-1", "messages": ["Hi"], "hooked": true})))
        recorded.map { |entry| {entry.operation, entry.status, entry.tokens.input} }
          .should eq([{"chat", "succeeded", 9_i64}])
        entries_of(message).should eq(recorded)
      end
    end

    it "names the provider when a protocol renders a compaction and cannot send it" do
      expect_raises(CrystalLLM::Error, "Fake doesn't support manual compaction") do
        ProtocolSpecRendersCompaction.new(offline).compact(hi)
      end
    end

    it "claims the error of a refused compaction" do
      FakeLLM.with_server(FakeLLM.error(400, "Invalid request")) do |provider, _requests|
        protocol = ProtocolSpecFull.new(provider, FakeLLM.model)

        error = expect_raises(CrystalLLM::BadRequestError) { protocol.compact(hi) }

        error.request_protocol.should be(protocol)
        error.request_payload.should eq(json_hash(%({"model": "fake-1", "messages": ["Hi"]})))
      end
    end
  end

  describe "#moderate" do
    it "posts the input and its attachments, and reads the result" do
      FakeLLM.with_server(FakeLLM.json({id: "modr_1"})) do |provider, requests|
        moderation = ProtocolSpecFull.new(provider).moderate(%w[one two], model: "fake-moderation",
          with: io_attachment("png", "photo.png"), provider_options: json_hash(%({"strict": true})))

        moderation.id.should eq("modr_1")
        moderation.model.should eq("fake-moderation")
        requests.first.resource.should eq("/v1/moderations")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-moderation", "input": ["one", "two"], "attachments": ["photo.png"], "strict": true})))
        entries_of(moderation).map { |entry| {entry.operation, entry.status} }.should eq([{"moderation", "succeeded"}])
      end
    end

    it "takes one text and no attachments" do
      FakeLLM.with_server(FakeLLM.json({id: "modr_1"})) do |provider, requests|
        ProtocolSpecFull.new(provider).moderate("one", model: nil)

        body(requests.first).should eq(JSON.parse(%({"input": "one"})))
      end
    end
  end

  describe "#paint" do
    it "returns the image the provider generated, with the configuration it downloads with" do
      FakeLLM.with_server(FakeLLM.json({url: "https://images.test/1.png"})) do |provider, requests|
        image = ProtocolSpecFull.new(provider).paint("a ruby", model: "fake-image", size: "1024x1024", count: 1,
          provider_options: json_hash(%({"quality": "high"})))

        image = image.as(CrystalLLM::Image)
        image.url.should eq("https://images.test/1.png")
        image.model.should eq("fake-image")
        image.config.should be(provider.config)
        requests.first.resource.should eq("/v1/images")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-image", "prompt": "a ruby", "size": "1024x1024", "n": 1, "quality": "high"})))
        entries_of(image).map { |entry| {entry.operation, entry.status} }.should eq([{"image", "succeeded"}])
      end
    end

    it "returns every image when the provider generated several, billing the first" do
      reply = FakeLLM.json({urls: ["https://images.test/1.png", "https://images.test/2.png"]})
      FakeLLM.with_server(reply) do |provider, _requests|
        images = ProtocolSpecFull.new(provider).paint("a ruby", model: "fake-image", size: nil, count: 2)

        images = images.as(Array(CrystalLLM::Image))
        images.map(&.url).should eq(["https://images.test/1.png", "https://images.test/2.png"])
        images.all? { |image| image.config == provider.config }.should be_true
        images.map { |image| entries_of(image).size }.should eq([1, 0])
      end
    end

    it "returns the one image of a response that lists a single one" do
      FakeLLM.with_server(FakeLLM.json({urls: ["https://images.test/1.png"]})) do |provider, _requests|
        ProtocolSpecFull.new(provider).paint("a ruby", model: "fake-image", size: nil)
          .as(CrystalLLM::Image).url.should eq("https://images.test/1.png")
      end
    end

    it "returns nil when the provider generated none" do
      FakeLLM.with_server(FakeLLM.json({created: 1})) do |provider, _requests|
        ProtocolSpecFull.new(provider).paint("a ruby", model: "fake-image", size: nil).should be_nil
      end
    end

    it "refuses reference images and masks the protocol cannot send, before any request" do
      FakeLLM.with_server(FakeLLM.json({url: "https://images.test/1.png"})) do |provider, requests|
        recorded = 0
        expect_raises(CrystalLLM::UnsupportedAttachmentError, "Unsupported attachment type: image reference") do
          ProtocolSpecFull.new(provider).paint("a ruby", model: "fake-image", size: nil,
            with: io_attachment("png", "ref.png"))
        end
        expect_raises(CrystalLLM::UnsupportedAttachmentError, /image reference/) do
          ProtocolSpecFull.new(provider).paint("a ruby", model: "fake-image", size: nil,
            mask: io_attachment("png", "mask.png"))
        end
        requests.size.should eq(recorded)
      end
    end

    it "sends reference images and a mask through a protocol that edits images" do
      FakeLLM.with_server(FakeLLM.json({url: "https://images.test/edited.png"})) do |provider, requests|
        image = ProtocolSpecMedia.new(provider).paint("add a hat", model: "fake-image", size: nil,
          with: [io_attachment("png", "ref-1.png"), io_attachment("png", "ref-2.png")],
          mask: io_attachment("png", "mask.png"))

        image.as(CrystalLLM::Image).url.should eq("https://images.test/edited.png")
        requests.first.resource.should eq("/v1/images/edits")
        body(requests.first).should eq(JSON.parse(%({"model": "fake-image", "prompt": "add a hat",
          "images": ["ref-1.png", "ref-2.png"], "mask": "mask.png"})))
      end
    end
  end

  describe "#animate_later" do
    it "submits the job and keeps the duration and resolution the request asked for" do
      FakeLLM.with_server(FakeLLM.json({id: "video_1", status: "queued"})) do |provider, requests|
        protocol = ProtocolSpecFull.new(provider)
        job = protocol.animate_later("a ruby spinning", model: "fake-video",
          provider_options: json_hash(%({"duration": "8s", "resolution": "720p", "seed": 7})))

        {job.id, job.model, job.status, job.duration, job.resolution}
          .should eq({"video_1", "fake-video", "queued", 8_i64, "720p"})
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/videos"})
        body(requests.first).should eq(JSON.parse(%({"model": "fake-video", "prompt": "a ruby spinning",
          "duration": "8s", "resolution": "720p", "seed": 7})))
      end
    end

    it "leaves the duration and resolution unset when the request names none" do
      FakeLLM.with_server(FakeLLM.json({id: "video_1"})) do |provider, _requests|
        job = ProtocolSpecFull.new(provider).animate_later(nil, model: "fake-video")

        {job.status, job.duration, job.resolution}.should eq({"pending", nil, nil})
      end
    end

    it "refuses with: and extend: together" do
      expect_raises(ArgumentError, "with: and extend: cannot be combined") do
        ProtocolSpecMedia.new(offline).animate_later("more", model: "fake-video",
          with: io_attachment("png", "ref.png"), extend: io_attachment("mp4", "clip.mp4"))
      end
    end

    it "refuses reference images the protocol cannot send" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, "Unsupported attachment type: video reference image") do
        ProtocolSpecFull.new(offline).animate_later("a ruby", model: "fake-video",
          with: io_attachment("png", "ref.png"))
      end
    end

    it "sends reference images through a protocol that takes them, to the URL the request calls for" do
      FakeLLM.with_server(FakeLLM.json({id: "video_2"})) do |provider, requests|
        ProtocolSpecMedia.new(provider).animate_later("a ruby", model: "fake-video",
          with: [io_attachment("png", "ref.png")]).id.should eq("video_2")

        requests.first.resource.should eq("/v1/videos/from_images")
        body(requests.first)["images"].should eq(JSON.parse(%(["ref.png"])))
      end
    end

    it "does not extend videos unless the protocol renders extensions" do
      expect_raises(CrystalLLM::Error, "Fake doesn't support video extension") do
        ProtocolSpecFull.new(offline).animate_later("more", model: "fake-video",
          extend: CrystalLLM::Video.new(data: "mp4 bytes"))
      end
    end

    it "extends a video through a protocol that renders extensions" do
      FakeLLM.with_server(FakeLLM.json({id: "video_3"})) do |provider, requests|
        job = ProtocolSpecMedia.new(provider).animate_later("more", model: "fake-video",
          extend: CrystalLLM::Video.new(data: "mp4 bytes"),
          provider_options: json_hash(%({"duration": 2.5, "resolution": "1080p"})))

        {job.id, job.duration, job.resolution}.should eq({"video_3", 2.5, "1080p"})
        requests.first.resource.should eq("/v1/videos/extensions")
        requests.first.headers["Content-Type"].should start_with("multipart/form-data")
        requests.first.body.should contain(%(filename="video.mp4"))
        requests.first.body.should contain("mp4 bytes")
      end
    end
  end

  describe "#video_extension_attachment" do
    it "wraps a Video's bytes as the one attachment a request carries" do
      attachment = ProtocolSpecFull.new(offline).video_extension_attachment(CrystalLLM::Video.new(data: "mp4 bytes"))

      attachment.filename.should eq("video.mp4")
      attachment.video?.should be_true
      attachment.content.should eq("mp4 bytes")
    end

    it "takes an attachment, or an IO, that holds a video" do
      protocol = ProtocolSpecFull.new(offline)
      clip = io_attachment("mp4 bytes", "clip.mp4")

      protocol.video_extension_attachment(clip).should be(clip)
      protocol.video_extension_attachment(IO::Memory.new("mp4 bytes")).filename.should eq("video.mp4")
    end

    it "refuses anything that is not a video" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, "Unsupported attachment type: image/png") do
        ProtocolSpecFull.new(offline).video_extension_attachment(io_attachment("png", "photo.png"))
      end
    end
  end

  describe "#parse_video_request" do
    it "reads the duration and the resolution out of a JSON request" do
      protocol = ProtocolSpecFull.new(offline)

      protocol.parse_video_request(json_hash(%({"duration": 8, "resolution": "720p", "prompt": "a ruby"})))
        .should eq({duration: 8_i64, resolution: "720p"})
      protocol.parse_video_request(json_hash(%({"prompt": "a ruby"}))).should eq({duration: nil, resolution: nil})
      protocol.video_request_settings(json_hash(%({"duration": 8, "resolution": "720p", "prompt": "a ruby"})))
        .should eq(json_hash(%({"duration": 8, "resolution": "720p"})))
    end

    it "reads them out of a form" do
      form = CrystalLLM::Transport::Multipart::Form.new
      form["duration"] = "4s"
      form["resolution"] = "1080p"
      form["video"] = CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("mp4"), "video/mp4", "a.mp4")
      numbers = CrystalLLM::Transport::Multipart::Form.new
      numbers["duration"] = 6

      ProtocolSpecFull.new(offline).parse_video_request(form).should eq({duration: 4_i64, resolution: "1080p"})
      ProtocolSpecFull.new(offline).parse_video_request(numbers).should eq({duration: 6_i64, resolution: nil})
    end
  end

  describe "#parse_video_seconds" do
    it "reads numbers and the strings providers spell seconds with" do
      protocol = ProtocolSpecFull.new(offline)

      protocol.parse_video_seconds(JSON::Any.new(8_i64)).should eq(8_i64)
      protocol.parse_video_seconds(JSON::Any.new(2.5)).should eq(2.5)
      protocol.parse_video_seconds(JSON::Any.new("8s")).should eq(8_i64)
      protocol.parse_video_seconds(JSON::Any.new("8")).should eq(8_i64)
      protocol.parse_video_seconds(JSON::Any.new("2.5s")).should eq(2.5)
      protocol.parse_video_seconds(JSON::Any.new("long")).should be_nil
      protocol.parse_video_seconds(JSON::Any.new(true)).should be_nil
      protocol.parse_video_seconds(nil).should be_nil
    end
  end

  describe "video jobs" do
    it "refreshes a job from its URL" do
      FakeLLM.with_server(FakeLLM.json({status: "completed"})) do |provider, requests|
        protocol = ProtocolSpecFull.new(provider)
        job = CrystalLLM::VideoJob.new(id: "video_1", protocol: protocol, model: "fake-video", duration: 8_i64)

        refreshed = protocol.refresh_video_job(job)

        {refreshed.status, refreshed.raw}.should eq({"completed", JSON.parse(%({"status": "completed"}))})
        {requests.first.method, requests.first.resource}.should eq({"GET", "/v1/videos/video_1"})
        job.status.should eq("pending")
      end
    end

    it "finds a job by id" do
      FakeLLM.with_server(FakeLLM.json({status: "processing"})) do |provider, requests|
        job = ProtocolSpecFull.new(provider).find_video_job("video_9", model: "fake-video")

        {job.id, job.status, job.model}.should eq({"video_9", "processing", "fake-video"})
        requests.first.resource.should eq("/v1/videos/video_9")
      end
    end

    it "downloads through the seam the protocol defines" do
      FakeLLM.with_server(FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")) do |provider, requests|
        protocol = ProtocolSpecFull.new(provider)
        video = protocol.download_video(CrystalLLM::VideoJob.new(id: "video_1", protocol: protocol))

        String.new(video.to_blob).should eq("mp4 bytes")
        requests.first.resource.should eq("/v1/videos/video_1/content")
      end
    end
  end

  describe "#speak" do
    it "posts the text and returns the audio" do
      FakeLLM.with_server(audio_reply("audio bytes")) do |provider, requests|
        speech = ProtocolSpecFull.new(provider).speak("Hello", model: "fake-tts", voice: "ada", format: nil,
          provider_options: json_hash(%({"speed": 1.5})))

        String.new(speech.data).should eq("audio bytes")
        {speech.model, speech.voice, speech.format, speech.mime_type}
          .should eq({"fake-tts", "ada", "mp3", "audio/mpeg"})
        requests.first.resource.should eq("/v1/speech")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-tts", "input": "Hello", "voice": "ada", "speed": 1.5})))
        entries_of(speech).map { |entry| {entry.operation, entry.status} }.should eq([{"speech", "succeeded"}])
      end
    end

    it "does not stream unless the protocol streams speech" do
      FakeLLM.with_server(audio_reply("audio bytes")) do |provider, requests|
        expect_raises(CrystalLLM::Error, "Fake doesn't support streaming speech with this protocol") do
          ProtocolSpecFull.new(provider).speak("Hello", model: "fake-tts", voice: nil, format: nil,
            on_chunk: ->(_chunk : CrystalLLM::SpeechChunk) { nil })
        end
        requests.should be_empty
      end
    end

    it "streams the audio in chunks through a protocol that streams speech" do
      FakeLLM.with_server(audio_reply("audio bytes")) do |provider, requests|
        chunks = [] of CrystalLLM::SpeechChunk

        speech = ProtocolSpecMedia.new(provider).speak("Hello", model: "fake-tts", voice: "ada", format: "wav",
          on_chunk: ->(chunk : CrystalLLM::SpeechChunk) { chunks << chunk; nil })

        chunks.should_not be_empty
        chunks.map { |chunk| String.new(chunk.data) }.join.should eq("audio bytes")
        chunks.map { |chunk| {chunk.format, chunk.mime_type} }.uniq.should eq([{"wav", "audio/wav"}])
        String.new(speech.data).should eq("audio bytes")
        {speech.format, speech.voice}.should eq({"wav", "ada"})
        requests.first.resource.should eq("/v1/speech/stream")
      end
    end
  end

  describe "#transcribe" do
    it "uploads the audio and returns the transcription" do
      FakeLLM.with_server(FakeLLM.json({text: "Hello there"})) do |provider, requests|
        transcription = ProtocolSpecFull.new(provider).transcribe(io_attachment("RIFF audio", "speech.wav"),
          model: "fake-stt", language: "en", format: "json", speaker_names: %w[Ada Bob],
          speaker_references: [io_attachment("RIFF ada", "ada.wav"), io_attachment("RIFF bob", "bob.wav")],
          provider_options: json_hash(%({"diarize": true})), prompt: "A greeting", temperature: 0.2)

        transcription.text.should eq("Hello there")
        transcription.model.should eq("fake-stt")
        request = requests.first
        request.resource.should eq("/v1/transcriptions")
        request.headers["Content-Type"].should start_with("multipart/form-data")
        request.body.should contain(%(name="file"; filename="speech.wav"))
        request.body.should contain("RIFF audio")
        {"model" => "fake-stt", "language" => "en", "response_format" => "json", "prompt" => "A greeting",
         "temperature" => "0.2", "speakers" => "Ada,Bob", "references" => "ada.wav,bob.wav",
         "diarize" => "true"}.each do |name, value|
          request.body.should contain(%(name="#{name}"\r\n\r\n#{value}\r\n))
        end
        entries_of(transcription).map { |entry| {entry.operation, entry.status} }
          .should eq([{"transcription", "succeeded"}])
      end
    end

    it "takes an IO, naming the upload after its format" do
      FakeLLM.with_server(FakeLLM.json({text: "Hello"})) do |provider, requests|
        ProtocolSpecFull.new(provider).transcribe(IO::Memory.new("audio"), model: "fake-stt", language: nil)
          .text.should eq("Hello")

        requests.first.body.should contain(%(name="file"; filename="attachment.octet-stream"))
        requests.first.body.should_not contain(%(name="language"))
      end
    end

    it "does not stream unless the protocol streams transcriptions" do
      FakeLLM.with_server(FakeLLM.json({text: "Hello there"})) do |provider, requests|
        expect_raises(CrystalLLM::Error, "Fake doesn't support streaming transcription") do
          ProtocolSpecFull.new(provider).transcribe(IO::Memory.new("audio"), model: "fake-stt", language: nil,
            on_chunk: ->(_chunk : CrystalLLM::TranscriptionChunk) { nil })
        end
        expect_raises(CrystalLLM::Error, "Fake doesn't support streaming transcription") do
          ProtocolSpecFull.new(provider).raise_transcription_streaming_unsupported
        end
        requests.should be_empty
      end
    end

    it "streams through a protocol that streams transcriptions" do
      FakeLLM.with_server(FakeLLM.json({text: "Hello there"})) do |provider, requests|
        chunks = [] of CrystalLLM::TranscriptionChunk

        transcription = ProtocolSpecMedia.new(provider).transcribe(IO::Memory.new("audio"), model: "fake-stt",
          language: nil, on_chunk: ->(chunk : CrystalLLM::TranscriptionChunk) { chunks << chunk; nil })

        transcription.text.should eq("Hello there")
        chunks.map { |chunk| {chunk.type, chunk.delta} }.should eq([{"delta", "Hello"}, {"delta", "there"}])
        requests.first.resource.should eq("/v1/transcriptions/stream")
      end
    end
  end

  describe "#build_audio_file_part" do
    it "keeps a file name that has an extension" do
      part = ProtocolSpecExposed.new(offline).audio_part(io_attachment("RIFF audio", "speech.wav"))

      part.original_filename.should eq("speech.wav")
      part.content_type.should eq("audio/wav")
      String.new(part.read).should eq("RIFF audio")
    end

    it "adds the detected format to a name without an extension" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "speech", mime_type: "audio/mpeg")

      ProtocolSpecExposed.new(offline).audio_part(attachment).original_filename.should eq("speech.mp3")
    end

    it "names audio whose name is empty" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "", mime_type: "audio/wav")

      ProtocolSpecExposed.new(offline).audio_part(attachment).original_filename.should eq("audio.wav")
    end

    it "wraps a source that is not an attachment yet" do
      part = ProtocolSpecExposed.new(offline).audio_part(IO::Memory.new("audio"))

      part.original_filename.should eq("attachment.octet-stream")
      part.content_type.should eq("application/octet-stream")
    end

    it "reads a path from the file" do
      path = File.tempname("protocol-spec", ".wav")
      File.write(path, "RIFF from disk")
      begin
        part = ProtocolSpecExposed.new(offline).audio_part(Path[path])

        part.original_filename.should eq(File.basename(path))
        String.new(part.read).should eq("RIFF from disk")
        part.io.close
      ensure
        File.delete(path)
      end
    end
  end

  describe "#ocr" do
    it "posts the document and reads the result" do
      FakeLLM.with_server(FakeLLM.json({model: "fake-ocr-2"})) do |provider, requests|
        ocr = ProtocolSpecFull.new(provider).ocr(io_attachment("%PDF", "scan.pdf"), model: "fake-ocr", pages: [1, 3],
          provider_options: json_hash(%({"tables": true})))

        ocr.model.should eq("fake-ocr-2")
        requests.first.resource.should eq("/v1/ocr")
        body(requests.first).should eq(JSON.parse(
          %({"model": "fake-ocr", "document": "scan.pdf", "pages": [1, 3], "tables": true})))
        entries_of(ocr).map { |entry| {entry.operation, entry.status} }.should eq([{"ocr", "succeeded"}])
      end
    end

    it "wraps a source that is not an attachment yet" do
      FakeLLM.with_server(FakeLLM.json({model: "fake-ocr"})) do |provider, requests|
        ProtocolSpecFull.new(provider).ocr(IO::Memory.new("%PDF"), model: "fake-ocr")

        body(requests.first).should eq(JSON.parse(%({"model": "fake-ocr", "document": "attachment"})))
      end
    end
  end

  describe "#rerank" do
    it "posts the query and documents, and hands the documents to the parser" do
      FakeLLM.with_server(FakeLLM.json({results: [] of String})) do |provider, requests|
        rerank = ProtocolSpecFull.new(provider).rerank("gems", %w[ruby crystal elixir], model: "fake-rerank", top_n: 2,
          provider_options: json_hash(%({"return_documents": false})))

        rerank.model.should eq("fake-rerank:3")
        requests.first.resource.should eq("/v1/rerank")
        body(requests.first).should eq(JSON.parse(%({"model": "fake-rerank", "query": "gems",
          "documents": ["ruby", "crystal", "elixir"], "top_n": 2, "return_documents": false})))
        entries_of(rerank).map { |entry| {entry.operation, entry.status} }.should eq([{"rerank", "succeeded"}])
      end
    end
  end

  describe "#judge" do
    it "posts the input and the questions, and hands the questions to the parser" do
      FakeLLM.with_server(FakeLLM.json({model: "fake-judge"})) do |provider, requests|
        questions = JudgeSpec.questions(%({"polite": {"type": "probability"}, "tone": {"type": "choice", "options": {"warm": null}}}))

        judgment = ProtocolSpecFull.new(provider).judge("Thanks a lot", questions: questions, model: "fake-judge",
          with: io_attachment("png", "photo.png"), provider_options: json_hash(%({"strict": true})))

        judgment.model.should eq("fake-judge:polite,tone")
        requests.first.resource.should eq("/v1/judgments")
        body(requests.first).should eq(JSON.parse(%({"model": "fake-judge", "input": "Thanks a lot",
          "questions": {"polite": "probability", "tone": "choice"},
          "attachments": ["photo.png"], "strict": true})))
        entries_of(judgment).map { |entry| {entry.operation, entry.status} }.should eq([{"judgment", "succeeded"}])
      end
    end

    it "takes JSON input" do
      FakeLLM.with_server(FakeLLM.json({model: "fake-judge"})) do |provider, requests|
        ProtocolSpecFull.new(provider).judge(JSON.parse(%({"reply": "Thanks"})), questions: NO_QUESTIONS,
          model: "fake-judge")

        body(requests.first)["input"].should eq(JSON.parse(%({"reply": "Thanks"})))
      end
    end
  end

  describe "explicit content caching" do
    it "caches content" do
      FakeLLM.with_server(FakeLLM.json({name: "caches/1"})) do |provider, requests|
        cached = ProtocolSpecFull.new(provider).cache_content("A long document", model: "fake-1", ttl: 3600_i64,
          instructions: "Answer from it", with: io_attachment("%PDF", "manual.pdf"))

        cached.name.should eq("caches/1")
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/caches"})
        body(requests.first).should eq(JSON.parse(%({"model": "fake-1", "content": "A long document", "ttl": "1h",
          "instructions": "Answer from it", "attachments": ["manual.pdf"]})))
      end
    end

    it "caches content without options" do
      FakeLLM.with_server(FakeLLM.json({name: "caches/1"})) do |provider, requests|
        ProtocolSpecFull.new(provider).cache_content("A long document", model: "fake-1")

        body(requests.first).should eq(JSON.parse(%({"model": "fake-1", "content": "A long document"})))
      end
    end

    it "finds a cache" do
      FakeLLM.with_server(FakeLLM.json({name: "abc"})) do |provider, requests|
        ProtocolSpecFull.new(provider).find_cache("abc").name.should eq("abc")

        {requests.first.method, requests.first.resource}.should eq({"GET", "/v1/caches/abc"})
      end
    end

    it "deletes a cache" do
      FakeLLM.with_server(FakeLLM.json({deleted: true})) do |provider, requests|
        ProtocolSpecFull.new(provider).delete_cache("abc").should be_true

        {requests.first.method, requests.first.resource}.should eq({"DELETE", "/v1/caches/abc"})
      end
    end

    it "extends a cache" do
      FakeLLM.with_server(FakeLLM.json({name: "abc"})) do |provider, requests|
        ProtocolSpecFull.new(provider).extend_cache("abc", ttl: 5.minutes).name.should eq("abc")

        {requests.first.method, requests.first.resource}.should eq({"PATCH", "/v1/caches/abc"})
        body(requests.first).should eq(JSON.parse(%({"ttl": "5m"})))
      end
    end
  end

  describe "operations of the protocols a provider registers under a fixed name" do
    it "refuses file operations on a protocol that defines none" do
      expect_raises(CrystalLLM::Error, "fake doesn't support file uploads") { bare.upload(IO::Memory.new("a")) }
      expect_raises(CrystalLLM::Error, "fake doesn't support file uploads") { bare.find("file_1") }
      expect_raises(CrystalLLM::Error, "fake doesn't support file uploads") { bare.download("file_1") }
      expect_raises(CrystalLLM::Error, "fake doesn't support file listing") { bare.list_uris("gs://bucket") }
    end

    it "refuses batch operations on a protocol that defines none" do
      expect_raises(CrystalLLM::Error, "fake doesn't support batch requests") do
        bare.create_batch([] of CrystalLLM::Protocol::Payload)
      end
      expect_raises(CrystalLLM::Error, "fake doesn't support batch requests") { bare.find_batch("batch_1") }
      expect_raises(CrystalLLM::Error, "fake doesn't support batch requests") { bare.cancel_batch("batch_1") }
      expect_raises(CrystalLLM::Error, "fake doesn't support batch requests") { bare.batch_results("batch_1") }
    end

    it "knows only whether a batch completed" do
      bare.parse_batch_status("in_progress", completed: false).should eq("pending")
      bare.parse_batch_status("weird", completed: true).should eq("succeeded")
      bare.parse_batch_status(nil, completed: false).should eq("pending")
    end

    it "refuses research on a protocol that defines none" do
      expect_raises(CrystalLLM::Error, "fake doesn't support research") do
        bare.create_research_job("Find gems", agent: nil)
      end
      expect_raises(CrystalLLM::Error, "fake doesn't support research") { bare.find_research_job("job_1") }
    end
  end

  describe "errors" do
    it "reads an error the way its provider does" do
      response = http_response(429, %({"error": {"message": "Slow down", "code": "rate_limited"}}))
      protocol = bare

      protocol.parse_error(response).should eq("Slow down")
      protocol.parse_error_code(response).should eq("rate_limited")
      protocol.error_status(response).should be_nil
    end
  end

  describe "#request_shape" do
    it "describes nothing by default" do
      bare.parse_request_shape(json_hash(%({"messages": []}))).should be_nil
      bare.request_shape(json_hash(%({"messages": []}))).should be_nil
    end

    it "describes a conversation request through parse_request_shape" do
      shape = FakeLLM::Chat.new(offline, FakeLLM.model).request_shape(
        json_hash(%({"messages": [{"role": "user", "content": "secret"}]})))

      shape.not_nil!.turns.map(&.to_s).should eq(["#0 user: text (6 chars)"])
    end
  end

  describe "#preprocess_message" do
    it "returns a message without attachments or foreign native content as it is" do
      message = FakeLLM.user("Hi")

      FakeLLM::Chat.new(offline, FakeLLM.model).preprocess_message(message).should be(message)
    end

    it "returns a message whose attachments need nothing as it is" do
      message = CrystalLLM::Message.new(role: "user", content: "Look", attachments: [io_attachment("png", "a.png")])
      handler = ->(_attachment : CrystalLLM::Attachment) { nil.as(CrystalLLM::Attachment?) }

      FakeLLM::Chat.new(offline, FakeLLM.model).preprocess_message(message, unsupported_attachment: handler)
        .should be(message)
    end
  end
end
