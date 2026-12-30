# A provider for the specs of the standalone operations: `FakeOps::Provider`
# ("fakeops") speaks every operation FakeLLM::Chat leaves out, so the entry
# points (`CrystalLLM.embed`, `.paint`, `.transcribe`, ...) can be driven
# end to end against the scripted server, with no network.
#
#     FakeOps.with_server(FakeLLM.json({model: "embed-1", vectors: [[0.1, 0.2]]})) do |requests|
#       CrystalLLM.embed("Hi", model: "embed-1", provider: :fakeops).vector # => [0.1, 0.2]
#     end
#
# `with_server` points the global configuration at the server and registers
# the provider; models are assumed to exist. The wire format: every
# operation posts a JSON object (a form for transcription) to an endpoint
# named after it and reads a JSON object back.
#
# - `POST embeddings` -> `{"model", "vectors": [[...]], "sparse": [{"1": 0.5}], "usage": {"input"}}`
# - `POST moderations` -> `{"id", "model", "results": [{"flagged", "categories", "category_scores"}]}`
# - `POST images` (`images/edits` with references) -> `{"images": [{"url", "data", "revised_prompt"}],
#   "mime_type", "model", "usage"}`
# - `POST videos` -> `{"id", "status"}`; `GET videos/:id` -> `{"status", "error", "cost"}`;
#   `GET videos/:id/content` -> the bytes
# - `POST speech` -> the bytes (`speech/stream` when streamed)
# - `POST transcriptions` -> `{"text", "language", "duration", "segments", "words", "usage"}`;
#   `transcriptions/stream` -> `{"events": [{"type", "delta", "text", "segment"}]}`
# - `POST ocr` -> `{"model", "pages": [{"index", "markdown"}], "usage"}`
# - `POST rerank` -> `{"model", "results": [{"index", "score"}], "usage": {"input", "search_units"}}`
# - `POST judgments` -> `{"model", "answers": {name: {"type", ...}}, "usage": {"input", "output"}}`
# - `POST tokenize` -> `{"ids": [...]}`
# - `POST caches`, `GET|PATCH|DELETE caches/:name` -> `{"name", "model", "expires_at", "tokens"}`
# - `POST research`, `GET research/:id`, `POST research/:id/cancel` -> `{"id", "agent", "status",
#   "report", "error", "usage": {"input", "output", "cost"}}` (the `research` protocol)
# - `POST batches`, `GET batches/:id`, `POST batches/:id/cancel` -> `{"id", "status", "counts",
#   "total", "cost"}`; `GET batches/:id/results` -> `{"results": [{"custom_id", "response":
#   {"status_code", "body"}, "error"}]}`, where a body with "vectors" is an embedding.
require "./fake_provider"

class CrystalLLM::Configuration
  nilable_string_option fakeops_api_key
  nilable_string_option fakeops_api_base
end

module FakeOps
  alias Payload = CrystalLLM::Protocol::Payload

  # Every operation, in the wire format described at the top of this file.
  class Protocol < FakeLLM::Chat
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

    def parse_embedding_response(response : CrystalLLM::Transport::Response, *, model : String?,
                                 text : EmbeddingInput) : CrystalLLM::Embedding
      FakeOps.embedding(response.body, model: model, single: !text.is_a?(Array))
    end

    def render_moderation_payload(input : ModerationInput, *, model : String?,
                                  with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                                  provider_options : Payload = Payload.new) : Payload
      names = attachments.empty? ? nil : attachments.map(&.filename)
      compact(json(model: model, input: input, attachments: names)).merge(provider_options)
    end

    def moderation_url : String
      "moderations"
    end

    def parse_moderation_response(response : CrystalLLM::Transport::Response, *,
                                  model : String?) : CrystalLLM::Moderation
      body = response.body
      results = (body["results"]?.try(&.as_a?) || [] of JSON::Any).map do |result|
        CrystalLLM::Moderation::Result.from_h(result)
      end
      CrystalLLM::Moderation.new(id: body["id"]?.try(&.as_s?), model: body["model"]?.try(&.as_s?) || model,
        results: results, raw: body)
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
      parse_image_responses(response, model: model).first?
    end

    def parse_image_responses(response : CrystalLLM::Transport::Response, *,
                              model : String?) : Array(CrystalLLM::Image)
      body = response.body
      (body["images"]?.try(&.as_a?) || [] of JSON::Any).map_with_index do |image, index|
        CrystalLLM::Image.new(
          url: image["url"]?.try(&.as_s?),
          data: image["data"]?.try(&.as_s?),
          mime_type: body["mime_type"]?.try(&.as_s?) || "image/png",
          revised_prompt: image["revised_prompt"]?.try(&.as_s?),
          model: body["model"]?.try(&.as_s?) || model,
          usage: index.zero? ? body["usage"]?.try(&.as_h?) : nil
        )
      end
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

    def video_extension_url : String
      "videos/extensions"
    end

    def render_video_extension_payload(prompt : String?, *, model : String?,
                                       extend source : CrystalLLM::Video | FileSource,
                                       provider_options : Payload = Payload.new) : Body
      attachment = video_extension_attachment(source)
      compact(json(model: model, prompt: prompt, video: attachment.filename)).merge(provider_options)
    end

    def parse_video_job(response : CrystalLLM::Transport::Response, *, model : String?,
                        duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : CrystalLLM::VideoJob
      CrystalLLM::VideoJob.new(id: response.body["id"].as_s, protocol: self, model: model,
        status: response.body["status"]?.try(&.as_s?) || "pending", raw: response.body, duration: duration,
        resolution: resolution)
    end

    def video_job_url(job : CrystalLLM::VideoJob) : String
      "videos/#{job.id}"
    end

    def parse_video_job_status(response : CrystalLLM::Transport::Response, *,
                               job : CrystalLLM::VideoJob) : CrystalLLM::VideoJob::State
      body = response.body
      usage = body["usage"]?
      tokens = usage ? CrystalLLM::Tokens.new(input: usage["input"]?.try(&.as_i64?),
        output: usage["output"]?.try(&.as_i64?)) : nil
      CrystalLLM::VideoJob::State.new(status: body["status"].as_s, raw: body, error: body["error"]?,
        reported_cost: body["cost"]?.try(&.as_f?), tokens: tokens)
    end

    def download_video(job : CrystalLLM::VideoJob) : CrystalLLM::Video
      if url = job.raw.try(&.["url"]?).try(&.as_s?)
        return CrystalLLM::Video.new(url: url, mime_type: "video/mp4", model: job.model, raw: job.raw)
      end

      bytes = @connection.get("videos/#{job.id}/content", raw: true).body_bytes
      CrystalLLM::Video.new(data: bytes, mime_type: "video/mp4", model: job.model,
        duration: job.raw.try(&.["seconds"]?).try(&.as_f?), raw: job.raw)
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
      CrystalLLM::Speech.new(data: response.body_bytes, model: model, voice: voice || "default-voice",
        format: format, characters: 5)
    end

    def stream_speech(payload : Body, *, model : String?, voice : String?, format : String?,
                      &block : CrystalLLM::SpeechChunk ->) : CrystalLLM::Speech
      stream_speech_response("speech/stream", payload, model: model, voice: voice, format: format, &block)
    end

    def render_transcription_options(*, timestamps : String | Symbol | Nil, format : String? = nil,
                                     streaming : Bool = false) : Payload
      return Payload.new if timestamps.nil?
      raise ArgumentError.new("fakeops supports word timestamps only") unless timestamps.to_s == "word"

      json(timestamps: "word")
    end

    def render_transcription_payload(file_part : CrystalLLM::Transport::Multipart::FilePart, *, model : String?,
                                     language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                     speaker_names : Array(String)? = nil,
                                     speaker_references : Array(CrystalLLM::Attachment)? = nil,
                                     provider_options : Payload = Payload.new, prompt : String? = nil,
                                     temperature : Float64? = nil) : Body
      form = CrystalLLM::Transport::Multipart::Form.new
      form["file"] = file_part
      {"model" => model, "language" => CrystalLLM::Transcription.language_field(language),
       "response_format" => format, "prompt" => prompt,
       "temperature" => temperature.try(&.to_s), "speakers" => speaker_names.try(&.join(",")),
       "references" => speaker_references.try(&.map(&.filename).join(","))}.each do |name, value|
        form[name] = value if value
      end
      provider_options.each { |name, value| form[name] = value.as_s? || value.to_json }
      form
    end

    def transcription_url : String
      "transcriptions"
    end

    def parse_transcription_response(response : CrystalLLM::Transport::Response, *,
                                     model : String?) : CrystalLLM::Transcription
      body = response.body
      usage = body["usage"]?
      CrystalLLM::Transcription.new(
        text: body["text"]?.try(&.as_s?),
        model: model,
        language: body["language"]?.try(&.as_s?),
        duration: body["duration"]?.try(&.as_f?),
        segments: body["segments"]?,
        words: body["words"]?,
        input_tokens: usage.try(&.["input"]?).try(&.as_i64?),
        output_tokens: usage.try(&.["output"]?).try(&.as_i64?),
        audio_seconds: usage.try(&.["seconds"]?).try(&.as_f?)
      )
    end

    def stream_transcription(payload : Body, *, model : String?,
                             &block : CrystalLLM::TranscriptionChunk ->) : CrystalLLM::Transcription
      events = @connection.post("transcriptions/stream", payload, usage: @usage_tracker).body["events"].as_a
      text = ""
      events.each do |event|
        chunk = CrystalLLM::TranscriptionChunk.new(type: event["type"]?.try(&.as_s?),
          delta: event["delta"]?.try(&.as_s?), text: event["text"]?.try(&.as_s?),
          segment: event["segment"]?.try(&.as_h?), raw: event)
        text += chunk.delta || ""
        text = chunk.text || text if chunk.done?
        block.call(chunk)
      end
      CrystalLLM::Transcription.new(text: text, model: model)
    end

    def render_ocr_payload(file : CrystalLLM::Attachment, *, model : String?, pages : Array(Int32)? = nil,
                           provider_options : Payload = Payload.new) : Body
      compact(json(model: model, document: file.filename, pages: pages)).merge(provider_options)
    end

    def ocr_url : String
      "ocr"
    end

    def parse_ocr_response(response : CrystalLLM::Transport::Response, *, model : String?) : CrystalLLM::OCR
      body = response.body
      CrystalLLM::OCR.new(pages: body["pages"]?, model: body["model"]?.try(&.as_s?) || model,
        usage: body["usage"]?, raw: body)
    end

    def render_rerank_payload(query : String, documents : CrystalLLM::Rerank::Documents, *,
                              model : String?, top_n : Int32? = nil,
                              provider_options : Payload = Payload.new) : Payload
      compact(json(model: model, query: query, documents: documents, top_n: top_n)).merge(provider_options)
    end

    def rerank_url : String
      "rerank"
    end

    def parse_rerank_response(response : CrystalLLM::Transport::Response, *, model : String?,
                              documents : CrystalLLM::Rerank::Documents = [] of String) : CrystalLLM::Rerank
      body = response.body
      results = body["results"].as_a.map do |result|
        index = result["index"].as_i
        CrystalLLM::Rerank::Result.new(index: index, document: documents[index]?, score: result["score"].as_f)
      end
      usage = body["usage"]?
      CrystalLLM::Rerank.new(results: results, model: body["model"]?.try(&.as_s?) || model, raw: body,
        input_tokens: usage.try(&.["input"]?).try(&.as_i64?),
        search_units: usage.try(&.["search_units"]?).try(&.as_i64?),
        reported_cost: usage.try(&.["cost"]?).try(&.as_f?))
    end

    # Sends each question as its instructions.
    def render_judgment_payload(input : JSON::Any | String | Nil, *,
                                questions : Hash(String, CrystalLLM::Judge::Question), model : String?,
                                with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                                provider_options : Payload = Payload.new) : Payload
      names = attachments.empty? ? nil : attachments.map(&.filename)
      rendered = questions.transform_values(&.instructions_data)
      compact(json(model: model, input: input, questions: rendered, attachments: names)).merge(provider_options)
    end

    def judgment_url : String
      "judgments"
    end

    def parse_judgment_response(response : CrystalLLM::Transport::Response, *,
                                questions : Hash(String, CrystalLLM::Judge::Question)) : CrystalLLM::Judgment
      body = response.body
      answers = {} of String => CrystalLLM::Judgment::Answer
      questions.each_key { |name| answers[name] = FakeOps.answer(body["answers"][name]) }
      usage = body["usage"]?
      tokens = CrystalLLM::Tokens.new(input: usage.try(&.["input"]?).try(&.as_i64?),
        output: usage.try(&.["output"]?).try(&.as_i64?))
      CrystalLLM::Judgment.new(answers: answers, model: body["model"]?.try(&.as_s?), raw: response,
        model_info: @model, tokens: tokens)
    end

    def render_tokenization_payload(text : String, *, model : String?) : Payload
      json(model: model, text: text)
    end

    def tokenization_url : String
      "tokenize"
    end

    def parse_tokenization_response(response : CrystalLLM::Transport::Response, *,
                                    model : String?) : CrystalLLM::Tokenization
      CrystalLLM::Tokenization.new(ids: response.body["ids"].as_a, model: model, raw: response.body)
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
      CrystalLLM::CachedContent.new(
        name: data["name"].as_s,
        model: data["model"]?.try(&.as_s?),
        provider_instance: @provider,
        created_at: data["created_at"]?.try(&.as_s?).try { |time| Time.parse_rfc3339(time) },
        expires_at: data["expires_at"]?.try(&.as_s?).try { |time| Time.parse_rfc3339(time) },
        tokens: data["tokens"]?.try(&.as_i64?),
        metadata: data.as_h
      )
    end

    # The usage a completion body reports, for a batch answer that could
    # not be read.
    def parse_completion_usage(data : JSON::Any)
      usage = data["usage"]?
      {input_tokens: usage.try(&.["input"]?).try(&.as_i64?), output_tokens: usage.try(&.["output"]?).try(&.as_i64?)}
    end

    private def validate_paint_inputs!(*, with attachments : Array(CrystalLLM::Attachment)?,
                                       mask : CrystalLLM::Attachment?) : Nil
    end

    private def validate_animate_inputs!(*, with attachments : Array(CrystalLLM::Attachment)) : Nil
    end
  end

  # The batch API, written with `Batch::Helpers` as a real protocol's is.
  module Batches
    include CrystalLLM::Batch::Helpers

    def create_batch(requests : Array(Payload)) : Payload
      single_batch_model!(requests, @provider.slug)
      lines = requests.map do |request|
        compact(json(custom_id: request["custom_id"]?, body: batch_payload(request, except: "temperature"),
          headers: request["headers"]?, array: request["text"]?.try(&.as_a?) ? true : nil))
      end
      parse_batch(@connection.post("batches", json(requests: lines), idempotent: false).body)
    end

    def find_batch(id : String) : Payload
      parse_batch(@connection.get("batches/#{id}").body)
    end

    def cancel_batch(id : String) : Payload
      parse_batch(@connection.post("batches/#{id}/cancel", Payload.new).body)
    end

    def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
      @connection.get("batches/#{id}/results").body["results"].as_a.map do |line|
        custom_id = line["custom_id"]?.try(&.as_s?)
        index = batch_result_index(custom_id)
        response = line["response"]?
        if batch_response_succeeded?(response)
          body = response.not_nil!["body"]
          if body["vectors"]?
            parsed_batch_result(index, custom_id) { FakeOps.embedding(body, model: nil, single: !body["array"]?) }
          else
            parsed_batch_result(index, custom_id, body) do
              parse_completion_body(body, raw: body.as_h) || raise CrystalLLM::Error.new("Empty batch answer")
            end
          end
        else
          status = line["status"]?.try(&.as_s?) || "failed"
          CrystalLLM::Batch::Result.new(index: index,
            failure_status: batch_failure(custom_id, batch_error_message(line), status: status))
        end
      end
    end

    def parse_batch_status(raw_status : String?, *, completed : Bool) : String
      return "pending" unless completed

      case raw_status
      when "done"      then "succeeded"
      when "cancelled" then "cancelled"
      else                  "failed"
      end
    end

    private def parse_batch(data : JSON::Any) : Payload
      status = data["status"]?.try(&.as_s?)
      cost = data["cost"]?.try(&.as_f?)
      compact(json(id: data["id"]?, raw_status: status, completed: %w[done cancelled failed].includes?(status),
        request_counts: data["counts"]?, request_count: data["total"]?,
        reported_cost: cost ? CrystalLLM::Cost.from_h({total: cost}).to_h : nil))
    end
  end

  # Hosted research tasks.
  class Research < CrystalLLM::Protocol
    def create_research_job(prompt : String, *, agent : String?, with sources = nil,
                            provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)? = nil,
                            provider_options : Payload = Payload.new) : CrystalLLM::ResearchJob
      names = CrystalLLM::Attachment.wrap(sources, config: @config).map(&.filename)
      payload = compact(json(agent: agent, input: prompt, attachments: names.empty? ? nil : names,
        tools: provider_tools)).merge(provider_options)
      response = @connection.post("research", payload, idempotent: false)
      CrystalLLM::ResearchJob.new(parse_state(response), id: response.body["id"].as_s, provider: slug,
        agent: response.body["agent"]?.try(&.as_s?) || agent, protocol: self)
    end

    def find_research_job(id : String) : CrystalLLM::ResearchJob
      response = @connection.get("research/#{id}")
      CrystalLLM::ResearchJob.new(parse_state(response), id: id, provider: slug,
        agent: response.body["agent"]?.try(&.as_s?), protocol: self)
    end

    def refresh_research_job(job : CrystalLLM::ResearchJob, *,
                             timeout : Float64? = nil) : CrystalLLM::ResearchJob::State
      parse_state(@connection.get("research/#{job.id}"))
    end

    def cancel_research_job(job : CrystalLLM::ResearchJob, *,
                            timeout : Float64? = nil) : CrystalLLM::ResearchJob::State
      parse_state(@connection.post("research/#{job.id}/cancel", Payload.new, idempotent: false))
    end

    private def parse_state(response : CrystalLLM::Transport::Response) : CrystalLLM::ResearchJob::State
      body = response.body
      usage = body["usage"]?
      tokens = usage ? CrystalLLM::Tokens.new(input: usage["input"]?.try(&.as_i64?),
        output: usage["output"]?.try(&.as_i64?), reported_cost: usage["cost"]?.try(&.as_f?)) : nil
      status = body["status"]?.try(&.as_s?) || "pending"
      message = body["report"]?.try(&.as_s?).try do |report|
        CrystalLLM::Message.new(role: "assistant", content: report, tokens: tokens,
          finish_reason: status == "incomplete" ? "max_tokens" : "stop")
      end
      CrystalLLM::ResearchJob::State.new(status: status, raw: body, error: body["error"]?.try(&.as_s?),
        message: message, tokens: tokens)
    end
  end

  class Provider < CrystalLLM::Provider
    protocol :ops, FakeOps::Protocol, batches: FakeOps::Batches
    protocol :research, FakeOps::Research
    protocol :files, FakeLLM::Files

    def self.display_name : String
      "FakeOps"
    end

    def self.configuration_options : Array(String)
      %w[fakeops_api_key fakeops_api_base]
    end

    def self.configuration_requirements : Array(String)
      %w[fakeops_api_key]
    end

    def self.assume_models_exist? : Bool
      true
    end

    def api_base : String
      @config.fakeops_api_base || "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {"Authorization" => "Bearer #{@config.fakeops_api_key}"}
    end

    # Batches cost half the standard price.
    def batch_cost_multiplier(*, model : CrystalLLM::Model, component : CrystalLLM::Cost::Component) : Float64?
      0.5
    end
  end

  # Records every event with the fields it started with and the payload it
  # ended with, whether or not the instrumented work raised.
  class Recorder < CrystalLLM::Instrumenter
    record Event, name : String, started : Array(String), payload : CrystalLLM::Support::Instrumentation::Payload

    getter events = [] of Event

    def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                   &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
      started = payload.keys
      begin
        block.call(payload)
      ensure
        @events << Event.new(name, started, payload)
      end
    end

    # The one event named *name*.
    def event(name : String) : Event
      events.find { |event| event.name == name } || raise "no #{name} event among #{events.map(&.name)}"
    end

    def named(name : String) : Array(Event)
      events.select { |event| event.name == name }
    end
  end

  # A model registry holding the given entries.
  class RegistryStore < CrystalLLM::Models::Registry::Store
    def initialize(@models : Array(CrystalLLM::Model))
    end

    def read : Array(CrystalLLM::Model)
      @models
    end
  end

  # Makes *ids* the models of the registry, all of this provider.
  def self.register_models(*ids : String) : Nil
    CrystalLLM.config.model_registry_store = RegistryStore.new(ids.map { |id| model(id) }.to_a)
    CrystalLLM::Models.reset!
  end

  # The payloads of the "usage.crystal_llm" events a Recorder saw.
  def self.usage(recorder : Recorder) : Array(CrystalLLM::Support::Instrumentation::Payload)
    recorder.named("usage.crystal_llm").map(&.payload)
  end

  # Installs a Recorder as the global instrumenter and returns it.
  def self.record : Recorder
    recorder = Recorder.new
    CrystalLLM.config.instrumenter = recorder
    recorder
  end

  # Reads an embedding out of `{"model", "vectors", "sparse", "usage"}`.
  def self.embedding(body : JSON::Any, *, model : String?, single : Bool) : CrystalLLM::Embedding
    vectors = body["vectors"].as_a.map(&.as_a.map(&.as_f))
    sparse = body["sparse"]?.try(&.as_a?).try(&.map do |weights|
      weights.as_h?.try(&.to_h { |token, weight| {token.to_i64, weight.as_f} })
    end)
    single &&= vectors.size == 1
    input_tokens = body["usage"]?.try(&.["input"]?).try(&.as_i64?)
    model = body["model"]?.try(&.as_s?) || model
    if single
      CrystalLLM::Embedding.new(vectors: vectors.first, sparse_vectors: sparse.try(&.first), model: model,
        input_tokens: input_tokens)
    else
      CrystalLLM::Embedding.new(vectors: vectors, sparse_vectors: sparse, model: model, input_tokens: input_tokens)
    end
  end

  # Reads one typed answer of a judgment.
  def self.answer(data : JSON::Any) : CrystalLLM::Judgment::Answer
    case data["type"].as_s
    when "probability"
      CrystalLLM::Probability.new(probability: data["probability"].as_f)
    when "choice"
      CrystalLLM::Choice.new(choice: data["choice"].as_s,
        probabilities: data["probabilities"].as_h.transform_values(&.as_f), confidence: data["confidence"].as_f)
    when "refusal"
      CrystalLLM::Refusal.new
    else
      probabilities = data["probabilities"].as_h.to_h { |index, value| {index.to_i, value.as_f} }
      CrystalLLM::Score.new(score: data["score"].as_f, levels: data["levels"].as_a, probabilities: probabilities,
        confidence: data["confidence"].as_f)
    end
  end

  # Registers the provider as "fakeops" and gives it credentials in the
  # global configuration, pointed at *api_base*.
  def self.configure(api_base : String? = nil, config : CrystalLLM::Configuration = CrystalLLM.config) : Nil
    CrystalLLM::Provider.register(:fakeops, FakeOps::Provider)
    config.fakeops_api_key = "fakeops-key"
    config.fakeops_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
  end

  # A provider instance for *api_base*, built from the global configuration.
  def self.provider(api_base : String? = nil) : FakeOps::Provider
    configure(api_base)
    FakeOps::Provider.new(CrystalLLM.config)
  end

  # A registry entry of the provider with checkable prices: 1 USD per
  # million input tokens and 2 per million output tokens, half that for
  # embeddings.
  def self.model(id : String = "ops-1") : CrystalLLM::Model
    CrystalLLM::Model.new(JSON.parse(%({"id": #{id.to_json}, "name": #{id.to_json}, "provider": "fakeops",
      "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}},
                  "embeddings": {"standard": {"input_per_million": 0.5}}}})).as_h)
  end

  # Runs a server that answers the nth request with the nth of *replies*
  # (the last one again once they run out), configures the provider for
  # it, and yields the requests received so far.
  def self.with_server(replies : Array(FakeLLM::Reply), & : Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies[{count, replies.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) do |base, requests|
      configure("#{base}/v1")
      yield requests
    end
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply, & : Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |requests| yield requests }
  end

  # The JSON body of a recorded request.
  def self.body(request : TransportSpec::Request) : JSON::Any
    JSON.parse(request.body)
  end
end
