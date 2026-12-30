# ported from spec/ruby_llm/provider_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_provider"
require "./support/fake_providers"
require "./support/judge_helpers"

class CrystalLLM::Configuration
  nilable_string_option provider_spec_api_key
  nilable_string_option provider_spec_api_base
  nilable_string_option provider_spec_protocol
end

# What the recording protocols below were asked to do.
module ProviderSpecLog
  record Call, protocol : String, built_for : String?, operation : String, arguments : String

  class_getter calls = [] of Call
  class_getter requests = [] of CrystalLLM::Provider::Request

  def self.record(protocol : CrystalLLM::Protocol, operation : String, **arguments) : Nil
    text = arguments.map { |name, value| "#{name}: #{value.is_a?(Hash) ? value.to_json : value.inspect}" }.join(", ")
    @@calls << Call.new(protocol.class.name, protocol.model.try(&.id), operation, text)
  end
end

# A protocol that replaces every standalone operation: it records what the
# provider handed it and answers with a canned result.
class ProviderSpecOps < CrystalLLM::Protocol
  def rejected_options(operation : String) : Array(String)
    case operation
    when "paint"      then ["count"]
    when "embed"      then ["title"]
    when "transcribe" then ["named_speakers"]
    else                   super
    end
  end

  def tool_search? : Bool
    true
  end

  def skipped_tool_call_error(tool_call : CrystalLLM::ToolCall) : String?
    "skipped #{tool_call.name}"
  end

  def tokenize(text : String, *, model : String?) : CrystalLLM::Tokenization
    ProviderSpecLog.record(self, "tokenize", text: text, model: model)
    CrystalLLM::Tokenization.new(ids: [1_i64, 2_i64], model: model)
  end

  def compact(messages : Array(CrystalLLM::Message), *, headers : Headers = Headers.new,
              before_request : Array(BeforeRequest) = [] of BeforeRequest,
              usage_recorder : UsageRecorder? = nil) : CrystalLLM::Message
    ProviderSpecLog.record(self, "compact", messages: messages.size, headers: headers,
      before_request: before_request.size, usage_recorder: !usage_recorder.nil?)
    CrystalLLM::Message.new(role: "assistant", content: "summary")
  end

  def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
            title : String? = nil, with sources = nil,
            provider_options : Payload = Payload.new) : CrystalLLM::Embedding
    ProviderSpecLog.record(self, "embed", text: text, model: model, dimensions: dimensions, task_type: task_type,
      title: title, with: sources, provider_options: provider_options)
    CrystalLLM::Embedding.new(vectors: [0.1], model: model)
  end

  def render_embedding(text : EmbeddingInput, *, model : String?, dimensions : Int32? = nil,
                       task_type : String? = nil, title : String? = nil,
                       provider_options : Payload = Payload.new) : Payload
    json(model: model, input: text, dimensions: dimensions)
  end

  def moderate(input : ModerationInput, *, model : String?, with sources = nil,
               provider_options : Payload = Payload.new) : CrystalLLM::Moderation
    ProviderSpecLog.record(self, "moderate", input: input, model: model, with: sources,
      provider_options: provider_options)
    CrystalLLM::Moderation.new(id: "modr_1", model: model, results: [] of CrystalLLM::Moderation::Result)
  end

  def paint(prompt : String, *, model : String?, size : String?, count : Int32? = nil, with sources = nil,
            mask = nil, provider_options : Payload = Payload.new) : CrystalLLM::Image | Array(CrystalLLM::Image) | Nil
    ProviderSpecLog.record(self, "paint", prompt: prompt, model: model, size: size, count: count, with: sources,
      mask: mask, provider_options: provider_options)
    CrystalLLM::Image.new(model: model)
  end

  def animate_later(prompt : String?, *, model : String?, with sources = nil,
                    extend source : CrystalLLM::Video | FileSource | Nil = nil,
                    provider_options : Payload = Payload.new) : CrystalLLM::VideoJob
    ProviderSpecLog.record(self, "animate_later", prompt: prompt, model: model, with: sources,
      extend: source.class.name, provider_options: provider_options)
    CrystalLLM::VideoJob.new(id: "video_1", protocol: self, model: model)
  end

  def find_video_job(id : String, *, model : String?) : CrystalLLM::VideoJob
    ProviderSpecLog.record(self, "find_video_job", id: id, model: model)
    CrystalLLM::VideoJob.new(id: id, protocol: self, model: model, status: "completed")
  end

  def speak(input : String, *, model : String?, voice : String?, format : String?,
            provider_options : Payload = Payload.new,
            on_chunk : Proc(CrystalLLM::SpeechChunk, Nil)? = nil) : CrystalLLM::Speech
    ProviderSpecLog.record(self, "speak", input: input, model: model, voice: voice, format: format,
      provider_options: provider_options, streaming: !on_chunk.nil?)
    on_chunk.try(&.call(CrystalLLM::SpeechChunk.new(data: "au".to_slice, format: "mp3")))
    CrystalLLM::Speech.new(data: "audio".to_slice, model: model, voice: voice)
  end

  def render_transcription_options(*, timestamps : String | Symbol | Nil, format : String? = nil,
                                   streaming : Bool = false) : Payload
    return Payload.new if timestamps.nil?

    json(timestamps: timestamps.to_s, granularity: "segment", streaming: streaming)
  end

  def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                 format : String? = nil,
                 speaker_names : Array(String)? = nil, speaker_references = nil,
                 provider_options : Payload = Payload.new, prompt : String? = nil,
                 temperature : Float64? = nil,
                 on_chunk : Proc(CrystalLLM::TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
    ProviderSpecLog.record(self, "transcribe", audio_file: audio_file.to_s, model: model, language: language,
      format: format, speaker_names: speaker_names, speaker_references: speaker_references,
      provider_options: provider_options, prompt: prompt, temperature: temperature, streaming: !on_chunk.nil?)
    on_chunk.try(&.call(CrystalLLM::TranscriptionChunk.new(type: "delta", delta: "tran")))
    CrystalLLM::Transcription.new(text: "transcript", model: model)
  end

  def ocr(file : FileSource, *, model : String?, pages : Array(Int32)? = nil,
          provider_options : Payload = Payload.new) : CrystalLLM::OCR
    ProviderSpecLog.record(self, "ocr", file: file.to_s, model: model, pages: pages,
      provider_options: provider_options)
    CrystalLLM::OCR.new(pages: nil, model: model)
  end

  def rerank(query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?, top_n : Int32? = nil,
             provider_options : Payload = Payload.new) : CrystalLLM::Rerank
    ProviderSpecLog.record(self, "rerank", query: query, documents: documents, model: model, top_n: top_n,
      provider_options: provider_options)
    CrystalLLM::Rerank.new(results: [] of CrystalLLM::Rerank::Result, model: model)
  end

  # Records each question as its instructions.
  def judge(input : JSON::Any | String | Nil, *, questions : Hash(String, CrystalLLM::Judge::Question),
            model : String?, with sources = nil, provider_options : Payload = Payload.new) : CrystalLLM::Judgment
    ProviderSpecLog.record(self, "judge", input: input, questions: questions.transform_values(&.instructions_data),
      model: model, with: sources,
      provider_options: provider_options)
    CrystalLLM::Judgment.new(answers: {} of String => CrystalLLM::Judgment::Answer, model: model)
  end

  def cache_content(content : String?, *, model : String?, ttl : CrystalLLM::Message::CacheTTL? = nil,
                    instructions : String? = nil, with sources = nil) : CrystalLLM::CachedContent
    ProviderSpecLog.record(self, "cache_content", content: content, model: model, ttl: ttl,
      instructions: instructions, with: sources)
    CrystalLLM::CachedContent.new(name: "caches/1")
  end

  def find_cache(name : String) : CrystalLLM::CachedContent
    ProviderSpecLog.record(self, "find_cache", name: name)
    CrystalLLM::CachedContent.new(name: name)
  end

  def delete_cache(name : String) : Bool
    ProviderSpecLog.record(self, "delete_cache", name: name)
    true
  end

  def extend_cache(name : String, *, ttl : CrystalLLM::Message::CacheTTL?) : CrystalLLM::CachedContent
    ProviderSpecLog.record(self, "extend_cache", name: name, ttl: ttl)
    CrystalLLM::CachedContent.new(name: name)
  end
end

# The protocol `resolve_protocol` names for judgments.
class ProviderSpecJudges < ProviderSpecOps
end

class ProviderSpecResearch < CrystalLLM::Protocol
  def create_research_job(prompt : String, *, agent : String?, with sources = nil,
                          provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)? = nil,
                          provider_options : Payload = Payload.new) : CrystalLLM::ResearchJob
    ProviderSpecLog.record(self, "create_research_job", prompt: prompt, agent: agent, with: sources,
      provider_tools: provider_tools.try(&.size), provider_options: provider_options)
    CrystalLLM::ResearchJob.new(id: "research_1", provider: slug, agent: agent, protocol: self, status: "pending")
  end

  def find_research_job(id : String) : CrystalLLM::ResearchJob
    ProviderSpecLog.record(self, "find_research_job", id: id)
    CrystalLLM::ResearchJob.new(id: id, provider: slug, agent: nil, protocol: self, status: "pending")
  end
end

# A provider that routes by request: chat goes to `FakeLLM::Chat`, every
# other operation to the recording protocol, judgments to one named in
# `resolve_protocol`. It exposes Provider's private helpers.
class ProviderSpecProvider < CrystalLLM::Provider
  protocol :chat, FakeLLM::Chat, batches: FakeLLM::Batches
  protocol :ops, ProviderSpecOps
  protocol :judges, ProviderSpecJudges
  protocol :research, ProviderSpecResearch
  protocol "bare", FakeLLM::Bare

  def self.display_name : String
    "ProviderSpec"
  end

  def self.configuration_options : Array(String)
    %w[provider_spec_api_key provider_spec_api_base]
  end

  def self.configuration_requirements : Array(String)
    %w[provider_spec_api_key]
  end

  def api_base : String
    configured_api_base("provider_spec_api_base", "http://127.0.0.1:9/v1")
  end

  def headers : Hash(String, String)
    {"X-Api-Key" => @config.provider_spec_api_key.to_s}
  end

  def protocol_for(model : CrystalLLM::Model?, request : Request) : CrystalLLM::Protocol.class
    ProviderSpecLog.requests << request
    return fetch_protocol("ops") if request.operation
    return fetch_protocol("bare") if model.try(&.id) == "bare-1"

    super
  end

  private def resolve_protocol(name : String | Symbol | Nil, model : CrystalLLM::Model?,
                               request : Request = Request.new) : CrystalLLM::Protocol.class
    name ||= "judges" if request.operation == "judge"
    super
  end

  def spec_resolve_protocol(name : String | Symbol | Nil, model : CrystalLLM::Model?,
                            request : Request = Request.new) : CrystalLLM::Protocol.class
    resolve_protocol(name, model, request)
  end

  def spec_fetch_protocol(name : String | Symbol | Nil) : CrystalLLM::Protocol.class
    fetch_protocol(name)
  end

  def spec_default_protocol : CrystalLLM::Protocol.class
    default_protocol
  end

  def spec_listing_protocol : CrystalLLM::Protocol.class
    listing_protocol
  end

  def spec_batch_protocol : CrystalLLM::Protocol.class
    batch_protocol
  end

  def spec_batch_protocol_for(requests : Array(CrystalLLM::Protocol::Payload)) : CrystalLLM::Protocol.class
    batch_protocol_for(requests)
  end

  def spec_batch_protocol_for_name(name : String | Symbol) : CrystalLLM::Protocol.class | Nil
    batch_protocol_for_name(name)
  end

  def spec_resolve_batch_protocol(protocol : CrystalLLM::Protocol.class | String | Symbol | Nil)
    resolve_batch_protocol(protocol)
  end

  def spec_configured_api_base(setting : String | Symbol, default : String? = nil, *, example : String? = default,
                               endpoints : Regex? = nil) : String
    configured_api_base(setting, default, example: example, endpoints: endpoints)
  end

  def spec_account_digest(*parts) : String
    account_digest(*parts)
  end

  def spec_model_id_for(model : CrystalLLM::Model | String | Nil) : String?
    model_id_for(model)
  end
end

ProviderSpecProvider.slug = "provider_spec"

# A subclass of a provider: it declares no protocol of its own.
class ProviderSpecAcme < ProviderSpecProvider
  def self.display_name : String
    "Acme"
  end
end

ProviderSpecAcme.slug = "provider_spec"

# The least a provider can be: an API base and one protocol that supports
# nothing. No files protocol, no batches, no requirements.
class ProviderSpecBareProvider < CrystalLLM::Provider
  protocol :bare, FakeLLM::Bare

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

# A provider that names no API base.
class ProviderSpecNoBase < CrystalLLM::Provider
end

# A provider whose batches cost half the standard price, except that cache
# reads get no further discount and third-party models have no known rate.
class ProviderSpecDiscount < CrystalLLM::Provider
  def api_base : String
    "http://127.0.0.1:9/v1"
  end

  def batch_cost_multiplier(*, model : CrystalLLM::Model, component : CrystalLLM::Cost::Component) : Float64?
    return nil if model.id.starts_with?("meta/")

    component.cache_read? ? 1.0 : 0.5
  end
end

# A capability augmenter, as a provider's `capabilities` returns one.
module ProviderSpecCapabilities
  extend CrystalLLM::Provider::CapabilityAugmenter

  def self.augment(capabilities : Array(String), *, model_id : String?,
                   modalities : Hash(String, JSON::Any)) : Array(String)
    added = capabilities.dup
    added << "tool_choice" if capabilities.includes?("function_calling")
    added << "transcription" if modalities["input"]?.try(&.as_a.map(&.as_s).includes?("audio"))
    added
  end
end

class ProviderSpecAugmented < ProviderSpecBareProvider
  def self.capabilities : CapabilityAugmenter?
    ProviderSpecCapabilities
  end
end

Spec.before_each do
  ProviderSpecLog.calls.clear
  ProviderSpecLog.requests.clear
end

private def provider_spec_config(api_base : String? = nil, protocol : String? = nil) : CrystalLLM::Configuration
  config = CrystalLLM.config.dup
  config.provider_spec_api_key = "spec-key"
  config.provider_spec_api_base = api_base
  config.provider_spec_protocol = protocol
  config.max_retries = 1
  config.retry_interval = 0.0
  config.retry_interval_randomness = 0.0
  config
end

private def spec_provider(protocol : String? = nil) : ProviderSpecProvider
  ProviderSpecProvider.new(provider_spec_config(nil, protocol))
end

# Runs a scripted server and yields a ProviderSpecProvider pointed at it.
private def with_spec_provider(*replies : FakeLLM::Reply, protocol : String? = nil,
                               & : ProviderSpecProvider, Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, count : Int32) do
    reply = replies[{count, replies.size}.min - 1]
    context.response.status_code = reply.status
    context.response.content_type = reply.content_type
    context.response.print(reply.body)
  end
  TransportSpec.with_server(handler) do |base, requests|
    yield ProviderSpecProvider.new(provider_spec_config("#{base}/v1", protocol)), requests
  end
end

private def fake_provider(api_base : String? = nil) : FakeLLM::Provider
  FakeLLM::Provider.new(FakeLLM.config(api_base))
end

private def bare_provider : ProviderSpecBareProvider
  ProviderSpecBareProvider.new(CrystalLLM::Configuration.new)
end

# An error response whose body is parsed JSON, as the transport hands one over.
private def json_response(body : String, status : Int32 = 400) : CrystalLLM::Transport::Response
  CrystalLLM::Transport::Response.new(status: status, body: JSON.parse(body))
end

private def last_call : ProviderSpecLog::Call
  ProviderSpecLog.calls.last
end

private def priced_model(pricing : String, id : String = "test-model") : CrystalLLM::Model
  model_from(%({"id": #{id.to_json}, "name": #{id.to_json}, "provider": "provider_spec", "pricing": #{pricing}}))
end

private STANDARD_PRICING = %({"text_tokens": {"standard": {"input_per_million": 1, "output_per_million": 5}}})

private def discount_provider : ProviderSpecDiscount
  ProviderSpecDiscount.new(CrystalLLM::Configuration.new)
end

private def tool_call(name : String = "lookup") : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: "call_1", name: name, provider_call_id: "provider_call_1")
end

# Ports spec/ruby_llm/provider_spec.rb @ ruby_llm 2.3.0.
#
# The upstream examples that use a shipped provider as the vehicle for
# base-class behaviour run here against `FakeLLM::Provider` and the
# spec-local providers above.
describe CrystalLLM::Provider do
  before_each { FakeLLM.register }

  it "explains that a subclass of a shipped provider declares its own protocols" do
    provider = ProviderSpecAcme.new(provider_spec_config)

    [FakeLLM.model, FakeLLM.model("bare-1")].each do |model|
      error = expect_raises(CrystalLLM::Error) do
        provider.protocol_for(model, CrystalLLM::Provider::Request.new)
      end
      error.message.to_s.should match(/Acme has no protocols.*declare them with `protocol`/)
    end
    ProviderSpecAcme.protocols.should be_empty
    ProviderSpecAcme.default_protocol.should be_nil
  end

  describe "#parse_error" do
    it "returns nil for empty error bodies on every provider" do
      [fake_provider, spec_provider, bare_provider].each do |provider|
        provider.parse_error(CrystalLLM::Transport::Response.new(status: 400, body: nil)).should be_nil
        provider.parse_error(http_response(400, "")).should be_nil
        provider.parse_error(json_response("{}")).should be_nil
        provider.parse_error(json_response("[]")).should be_nil
      end
    end
  end

  describe "#batch_cost" do
    tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000)

    it "uses half-price inference for providers whose batch routes guarantee it" do
      cost = discount_provider.batch_cost(tokens, model: priced_model(STANDARD_PRICING))

      cost.total.not_nil!.should be_close(0.0055, 1e-12)
    end

    it "prices thinking billed as output at the batch rate" do
      thinking_tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, thinking: 500)

      cost = discount_provider.batch_cost(thinking_tokens, model: priced_model(STANDARD_PRICING))

      cost.thinking.should be_nil
      cost.total.not_nil!.should be_close(0.0055, 1e-12)
    end

    it "prices thinking billed as output at an explicit batch rate" do
      model = priced_model(%({"text_tokens": {
        "standard": {"input_per_million": 1, "output_per_million": 5},
        "batch": {"input_per_million": 0.4, "output_per_million": 2}}}))
      thinking_tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, thinking: 500)

      discount_provider.batch_cost(thinking_tokens, model: model).total.not_nil!.should be_close(0.0044, 1e-12)
    end

    it "prices separately billed thinking at the batch rate" do
      model = priced_model(%({"text_tokens": {"standard": {
        "input_per_million": 1, "output_per_million": 5, "reasoning_output_per_million": 10}}}))
      thinking_tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, thinking: 500)

      cost = discount_provider.batch_cost(thinking_tokens, model: model)

      cost.thinking.not_nil!.should be_close(0.0025, 1e-12)
      cost.total.not_nil!.should be_close(0.008, 1e-12)
    end

    it "leaves provider-variable batch rates unknown" do
      discount_provider.batch_cost(tokens, model: priced_model(STANDARD_PRICING, id: "meta/test-model")).total
        .should be_nil
      bare_provider.batch_cost(tokens, model: priced_model(STANDARD_PRICING)).total.should be_nil
    end

    it "does not count unused components as missing when no batch rate applies" do
      unused = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, cache_read: 0)

      cost = bare_provider.batch_cost(unused, model: priced_model(STANDARD_PRICING))

      cost.missing?(CrystalLLM::Cost::Component::Input).should be_true
      cost.missing?(CrystalLLM::Cost::Component::CacheRead).should be_false
    end

    it "does not present a partial component sum as a complete batch cost" do
      model = priced_model(%({"text_tokens": {"standard": {"input_per_million": 1}}}))

      cost = discount_provider.batch_cost(tokens, model: model)

      cost.input.should eq(0.0005)
      cost.output.should be_nil
      cost.total.should be_nil
    end

    it "does not combine batch and context-cache discounts" do
      cached_tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, cache_read: 3_000)
      model = priced_model(%({"text_tokens": {"standard": {
        "input_per_million": 1, "output_per_million": 5, "cache_read_input_per_million": 0.1}}}))

      cost = discount_provider.batch_cost(cached_tokens, model: model)

      cost.input.should eq(0.0005)
      cost.output.should eq(0.005)
      cost.cache_read.not_nil!.should be_close(0.0003, 1e-12)
      cost.total.not_nil!.should be_close(0.0058, 1e-12)
    end

    it "uses explicit batch rates before provider defaults" do
      model = priced_model(%({"text_tokens": {
        "standard": {"input_per_million": 1, "output_per_million": 5, "cache_read_input_per_million": 0.1},
        "batch": {"input_per_million": 0.4, "output_per_million": 2, "cache_read_input_per_million": 0.02}}}))
      cached_tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, cache_read: 3_000)

      cost = discount_provider.batch_cost(cached_tokens, model: model)

      cost.input.should eq(0.0004)
      cost.output.should eq(0.004)
      cost.cache_read.not_nil!.should be_close(0.00006, 1e-12)
      cost.total.not_nil!.should be_close(0.00446, 1e-12)
    end

    it "applies the batch modifier to long-context rates" do
      model = priced_model(%({"text_tokens": {
        "standard": {"input_per_million": 1, "output_per_million": 5},
        "batch": {"input_per_million": 0.5, "output_per_million": 2.5},
        "long_context": {"input_per_million": 2, "output_per_million": 8},
        "long_context_threshold": 1000}}))
      long_tokens = CrystalLLM::Tokens.new(input: 2_000, output: 1_000)

      cost = discount_provider.batch_cost(long_tokens, model: model)

      cost.input.should eq(0.002)
      cost.output.should eq(0.004)
      cost.total.should eq(0.006)
    end

    it "keeps an exact provider-reported batch total" do
      reported = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, reported_cost: 0.008)

      discount_provider.batch_cost(reported, model: priced_model(STANDARD_PRICING)).total.should eq(0.008)
    end

    # Crystal port additions.
    it "prices at the standard rate when the model is unknown" do
      cost = discount_provider.batch_cost(tokens, model: nil)

      cost.total.should be_nil
      cost.tokens?.should be_true
    end

    it "uses the batch tier of the registry when the provider has no multiplier" do
      model = priced_model(%({"text_tokens": {
        "standard": {"input_per_million": 1, "output_per_million": 5},
        "batch": {"input_per_million": 0.4, "output_per_million": 2}}}))

      cost = bare_provider.batch_cost(tokens, model: model, category: :text_tokens)

      cost.input.should eq(0.0004)
      cost.output.should eq(0.004)
      cost.total.not_nil!.should be_close(0.0044, 1e-12)
    end

    it "has no batch multiplier and no long-context pricing by default" do
      model = priced_model(STANDARD_PRICING)
      pricing = model.pricing.category?("text_tokens").not_nil!

      bare_provider.batch_cost_multiplier(model: model, component: CrystalLLM::Cost::Component::Input).should be_nil
      bare_provider.long_context_pricing?(pricing, tokens).should be_false
    end

    it "reports the components a batch has no price for" do
      model = priced_model(%({"text_tokens": {"standard": {"input_per_million": 1}}}))
      provider = discount_provider
      standard = CrystalLLM::Cost.new(tokens: tokens, model: model)

      amounts = provider.batch_cost_amounts(standard: standard, batch: nil, batch_tier: nil, model: model)

      amounts[CrystalLLM::Cost::Component::Input].should eq(0.0005)
      amounts[CrystalLLM::Cost::Component::Output].should be_nil
      provider.batch_cost_missing(amounts, standard).should eq([CrystalLLM::Cost::Component::Output])
    end
  end

  describe ".register" do
    # ruby_llm defines the options at registration; here the provider's file
    # declares them on Configuration.
    it "registers provider configuration options on Configuration" do
      config = CrystalLLM::Configuration.new

      (FakeLLM::Provider.configuration_options + ["fake_protocol"]).each do |key|
        CrystalLLM::Configuration.options.should contain(key)
      end
      config.fake_api_key = "key"
      config.fake_api_key.should eq("key")
      config["fake_api_key"]?.should eq("key")
    end

    it "registers a provider shard's model catalog" do
      CrystalLLM::Provider.register(:fake, FakeLLM::Provider, models: "data/fake-models.json")

      CrystalLLM::Provider.model_registry_files.should eq({"fake" => "data/fake-models.json"})

      CrystalLLM::Provider.register(:fake, FakeLLM::Provider)

      CrystalLLM::Provider.model_registry_files.should be_empty
    end

    it "stamps the slug and lists the provider" do
      CrystalLLM::Provider.register("renamed", ProviderSpecBareProvider)

      ProviderSpecBareProvider.slug.should eq("renamed")
      bare_provider.slug.should eq("renamed")
      CrystalLLM::Provider.providers["renamed"].should eq(ProviderSpecBareProvider)
      CrystalLLM::Provider.resolve(:renamed).should eq(ProviderSpecBareProvider)
      CrystalLLM::Provider.resolve("renamed").should eq(ProviderSpecBareProvider)
      CrystalLLM::Provider.resolve!(:renamed).should eq(ProviderSpecBareProvider)
    end

    it "resolves nothing for an unknown name" do
      CrystalLLM::Provider.resolve("nope").should be_nil
      expect_raises(CrystalLLM::Error, %(Unknown provider: "nope". Available providers: fake)) do
        CrystalLLM::Provider.resolve!("nope")
      end
    end
  end

  describe ".configured?" do
    it "treats blank required configuration as missing" do
      config = CrystalLLM::Configuration.new
      config.fake_api_key = ""

      FakeLLM::Provider.configured?(config).should be_false

      config.fake_api_key = "key"

      FakeLLM::Provider.configured?(config).should be_true
      FakeLLM::Provider.new(config).configured?.should be_true
    end
  end

  describe "provider configuration schema" do
    it "keeps requirements as a subset of declared configuration options" do
      [FakeLLM::Provider, ProviderSpecProvider, ProviderSpecBareProvider].each do |provider_class|
        (provider_class.configuration_requirements - provider_class.configuration_options).should be_empty
      end
    end

    it "exposes aggregated provider options through Configuration" do
      CrystalLLM::Configuration.options.should contain("fake_api_base")
      CrystalLLM::Configuration.options.should contain("provider_spec_api_key")
      CrystalLLM::Configuration.options.should contain("request_timeout")
      CrystalLLM::Configuration.options.should contain("model_registry_store")
    end
  end

  describe "with API base configuration" do
    it "uses the configured API base" do
      fake_provider("https://fake-proxy.example.com/v1").api_base.should eq("https://fake-proxy.example.com/v1")
    end

    it "keeps the default for a provider with a built-in endpoint" do
      fake_provider.api_base.should eq("http://127.0.0.1:9/v1")
    end

    it "returns the setting as given" do
      provider = spec_provider

      provider.spec_configured_api_base("provider_spec_api_base", "https://api.example.com/v1")
        .should eq("https://api.example.com/v1")
      provider.config.provider_spec_api_base = "HTTP://localhost:8080/v1/?x=1"
      provider.spec_configured_api_base(:provider_spec_api_base, "https://api.example.com/v1")
        .should eq("HTTP://localhost:8080/v1/?x=1")
    end

    it "refuses a base without an http(s) scheme" do
      message = "fake_api_base should look like http://127.0.0.1:9/v1, starting with http:// or https://, " \
                "got \"fake-proxy.example.com/v1\""
      expect_raises(CrystalLLM::ConfigurationError, message) do
        fake_provider("fake-proxy.example.com/v1").api_base
      end
    end

    it "refuses a missing base, naming the example" do
      provider = spec_provider

      message = "provider_spec_api_base should look like https://<resource>.example.com, " \
                "starting with http:// or https://, got nil"
      expect_raises(CrystalLLM::ConfigurationError, message) do
        provider.spec_configured_api_base("provider_spec_api_base", example: "https://<resource>.example.com")
      end
    end

    it "refuses a base that ends in an endpoint the protocol adds itself" do
      message = "fake_api_base should look like http://127.0.0.1:9/v1 (without /chat), " \
                "got \"http://127.0.0.1:9/v1/chat/?debug=1\""
      expect_raises(CrystalLLM::ConfigurationError, message) do
        fake_provider("http://127.0.0.1:9/v1/chat/?debug=1").api_base
      end
    end
  end

  describe "protocol resolution" do
    model = FakeLLM.model

    it "defaults to the first declared protocol" do
      ProviderSpecProvider.default_protocol.should eq("chat")
      FakeLLM::Provider.default_protocol.should eq("chat")
      ProviderSpecBareProvider.default_protocol.should eq("bare")
    end

    it "routes through protocol_for by default" do
      provider = spec_provider

      provider.spec_resolve_protocol(nil, model).should eq(provider.protocols["chat"])
      ProviderSpecLog.requests.size.should eq(1)
    end

    it "routes models away from the default" do
      provider = spec_provider

      provider.spec_resolve_protocol(nil, FakeLLM.model("bare-1")).should eq(provider.protocols["bare"])
    end

    it "prefers the configured protocol over routing" do
      provider = spec_provider("bare")

      provider.spec_resolve_protocol(nil, model).should eq(provider.protocols["bare"])
      ProviderSpecLog.requests.should be_empty
    end

    it "prefers an explicit protocol over the configured one" do
      provider = spec_provider("bare")

      provider.spec_resolve_protocol(:chat, model).should eq(provider.protocols["chat"])
      provider.spec_resolve_protocol("ops", model).should eq(ProviderSpecOps)
    end

    it "lists models through the declared protocol whatever the chat protocol is" do
      provider = spec_provider("ops")

      provider.spec_default_protocol.should eq(ProviderSpecOps)
      provider.spec_listing_protocol.should eq(provider.protocols["chat"])

      with_spec_provider(FakeLLM.json({data: [{id: "fake-1"}, {id: "fake-2"}]}), protocol: "ops") do |served, requests|
        served.list_models.map(&.id).should eq(%w[fake-1 fake-2])
        served.list_models.map(&.provider).uniq!.should eq(["provider_spec"])
        requests.first.resource.should eq("/v1/models")
        requests.first.headers["X-Api-Key"].should eq("spec-key")
      end
    end

    it "routes one-shot APIs through protocol_for" do
      provider = spec_provider
      routed = FakeLLM.model("routed-1")

      provider.embed("hello", model: routed, dimensions: nil)
      provider.moderate("hello", model: routed)
      provider.paint("hello", model: routed, size: "1024x1024")
      provider.speak("hello", model: routed, voice: nil, format: nil)
      provider.transcribe("audio.mp3", model: routed, language: nil)

      ProviderSpecLog.requests.map(&.operation).should eq(%w[embed moderate paint speak transcribe])
      ProviderSpecLog.calls.map(&.protocol).uniq!.should eq(["ProviderSpecOps"])
      ProviderSpecLog.calls.map(&.built_for).uniq!.should eq(["routed-1"])
      ProviderSpecLog.calls.map(&.operation).should eq(%w[embed moderate paint speak transcribe])
      ProviderSpecLog.calls.map(&.arguments).should eq([
        %(text: "hello", model: "routed-1", dimensions: nil, task_type: nil, title: nil, with: nil, ) +
        "provider_options: {}",
        %(input: "hello", model: "routed-1", with: nil, provider_options: {}),
        %(prompt: "hello", model: "routed-1", size: "1024x1024", count: nil, with: nil, mask: nil, ) +
        "provider_options: {}",
        %(input: "hello", model: "routed-1", voice: nil, format: nil, provider_options: {}, streaming: false),
        %(audio_file: "audio.mp3", model: "routed-1", language: nil, format: nil, speaker_names: nil, ) +
        "speaker_references: nil, provider_options: {}, prompt: nil, temperature: nil, streaming: false",
      ])
    end

    it "raises on protocols the provider does not speak" do
      expect_raises(CrystalLLM::Error,
        "gemini is not a protocol of ProviderSpec. Available: chat, ops, judges, research, bare") do
        spec_provider.spec_resolve_protocol(:gemini, model)
      end
      expect_raises(CrystalLLM::Error, "gemini is not a protocol of Fake. Available: chat, bare, files") do
        fake_provider.render([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil, model: model,
          protocol: "gemini")
      end
    end

    it "raises on a configured protocol the provider does not speak" do
      expect_raises(CrystalLLM::Error, "responses is not a protocol of ProviderSpec.") do
        spec_provider("responses").spec_default_protocol
      end
    end

    it "uses the declared default as the batch protocol" do
      provider = spec_provider("bare")

      provider.spec_batch_protocol.should eq(ProviderSpecProvider::ChatWithBatches)
      provider.spec_batch_protocol.batches?.should be_true
      provider.spec_batch_protocol_for([] of CrystalLLM::Protocol::Payload)
        .should eq(ProviderSpecProvider::ChatWithBatches)
      provider.batches?.should be_true
    end

    # Crystal port additions: the `protocol` macro and the lookups around it.
    it "registers protocols by name, in order, composing batches into a subclass" do
      ProviderSpecProvider.protocols.keys.should eq(%w[chat ops judges research bare])
      ProviderSpecProvider.protocols["ops"].should eq(ProviderSpecOps)
      ProviderSpecProvider.protocols["bare"].should eq(FakeLLM::Bare)
      (ProviderSpecProvider::ChatWithBatches < FakeLLM::Chat).should be_true
      ProviderSpecProvider::ChatWithBatches.batches?.should be_true
      FakeLLM::Chat.batches?.should be_false
      FakeLLM::Provider.protocols["chat"].should eq(FakeLLM::Provider::ChatWithBatches)
      spec_provider.protocols.should be(ProviderSpecProvider.protocols)
    end

    it "registers a protocol at runtime, as the macro does" do
      before = ProviderSpecAugmented.protocols.size
      before.should eq(0)

      ProviderSpecAugmented.register_protocol(:bare, FakeLLM::Bare).should eq(FakeLLM::Bare)
      ProviderSpecAugmented.register_protocol("ops", ProviderSpecOps)

      ProviderSpecAugmented.default_protocol.should eq("bare")
      ProviderSpecAugmented.protocols.keys.should eq(%w[bare ops])
      ProviderSpecBareProvider.protocols.keys.should eq(%w[bare])
    ensure
      ProviderSpecAugmented.protocols.clear
    end

    it "fetches a protocol by String or Symbol" do
      provider = spec_provider

      provider.spec_fetch_protocol("ops").should eq(ProviderSpecOps)
      provider.spec_fetch_protocol(:ops).should eq(ProviderSpecOps)
      expect_raises(CrystalLLM::Error, " is not a protocol of ProviderSpec.") { provider.spec_fetch_protocol(nil) }
    end

    it "explains a provider without protocols" do
      message = "Acme has no protocols. A provider subclass does not inherit its parent's protocols, " \
                "so declare them with `protocol`."
      expect_raises(CrystalLLM::Error, message) do
        ProviderSpecAcme.new(provider_spec_config).spec_fetch_protocol("chat")
      end
    end

    it "names a protocol for an operation in resolve_protocol" do
      provider = spec_provider

      provider.spec_resolve_protocol(nil, model, CrystalLLM::Provider::Request.new(operation: :judge))
        .should eq(ProviderSpecJudges)
      provider.spec_resolve_protocol(nil, model, CrystalLLM::Provider::Request.new(operation: "rerank"))
        .should eq(ProviderSpecOps)
      provider.spec_resolve_protocol("chat", model, CrystalLLM::Provider::Request.new(operation: "judge"))
        .should eq(provider.protocols["chat"])
    end

    it "describes a chat request to protocol_for" do
      tools = FakeLLM.tools(FakeLLM::Tool.new("lookup"))
      schema = json_hash(%({"type": "object"}))
      thinking = CrystalLLM::Thinking::Config.new(effort: "high")
      prefs = json_hash(%({"choice": "required"}))
      messages = [FakeLLM.user("Hi")]

      spec_provider.render(messages, tools: tools, temperature: 0.2, model: model, schema: schema,
        thinking: thinking, citations: true, tool_prefs: prefs)

      request = ProviderSpecLog.requests.last
      request.operation.should be_nil
      request.tools.keys.should eq(["lookup"])
      request.schema.should eq(schema)
      request.thinking.should be(thinking)
      request.tool_prefs.should eq(prefs)
      request.citations?.should be_true
      request.provider_tools.should be_empty
      request.messages.should eq(messages)
    end

    it "describes an empty request by default" do
      request = CrystalLLM::Provider::Request.new

      request.operation.should be_nil
      request.tools.should be_empty
      request.schema.should be_nil
      request.thinking.should be_nil
      request.tool_prefs.should be_nil
      request.citations?.should be_false
      request.provider_tools.should be_empty
      request.messages.should be_empty
    end

    it "honours the <slug>_protocol configuration option" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, requests|
        provider.config.fake_protocol = "bare"

        expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
          provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil, model: model)
        end
        requests.should be_empty

        provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil, model: model,
          protocol: "chat").content.should eq("Hello")
        requests.size.should eq(1)
      end
    end

    it "honours an explicit protocol argument" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, requests|
        expect_raises(CrystalLLM::Error, "Fake doesn't support chat") do
          provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil, model: model,
            protocol: :bare)
        end
        requests.should be_empty
      end
    end
  end

  describe "files protocol registration" do
    it "exposes provider-managed files only where implemented" do
      fake_provider.files?.should be_true
      (fake_provider.protocols["files"] <= CrystalLLM::Protocol).should be_true
      spec_provider.files?.should be_false
      bare_provider.files?.should be_false
    end
  end

  describe "base implementations" do
    it "requires subclasses to name an API base" do
      expect_raises(NotImplementedError) { ProviderSpecNoBase.new(CrystalLLM::Configuration.new).api_base }
    end

    it "sends no headers by default" do
      bare_provider.headers.should be_empty
    end

    it "reports no capability augmenter and no configuration requirements" do
      bare_provider.capabilities.should be_nil
      bare_provider.configuration_requirements.should be_empty
      CrystalLLM::Provider.configuration_options.should be_empty
      CrystalLLM::Provider.configuration_requirements.should be_empty
      CrystalLLM::Provider.capabilities.should be_nil
    end

    it "does not require a final transcription event" do
      bare_provider.transcription_done_event_required?.should be_false
    end

    it "is remote and does not assume models exist" do
      bare_provider.local?.should be_false
      bare_provider.assume_models_exist?.should be_false
      bare_provider.configured?.should be_true
      ProviderSpecBareProvider.local?.should be_false
      ProviderSpecBareProvider.remote?.should be_true
      ProviderSpecBareProvider.assume_models_exist?.should be_false
      SpecLocalProvider.local?.should be_true
      SpecLocalProvider.remote?.should be_false
    end

    it "names itself from the class" do
      fake_provider.name.should eq("Fake")
      fake_provider.slug.should eq("fake")
      ProviderSpecNoBase.display_name.should eq("ProviderSpecNoBase")
      ProviderSpecNoBase.slug.should eq("providerspecnobase")
      FakeLLM::Bare.new(fake_provider).slug.should eq("fake")
    end

    # Crystal port additions: the remaining hooks and their defaults.
    it "names itself to OpenTelemetry by its slug" do
      FakeLLM::Provider.open_telemetry_name.should eq("fake")
      ProviderSpecProvider.open_telemetry_name.should eq("provider_spec")
    end

    it "shows its slug when inspected" do
      fake_provider.inspect.should eq(%(#<FakeLLM::Provider slug: "fake">))
    end

    it "has no retry delay, error status, or account identity of its own" do
      response = http_response(429, "slow down")

      bare_provider.retry_delay(response).should be_nil
      bare_provider.error_status(response).should be_nil
      bare_provider.account_identity.should be_nil
      bare_provider.original_image_detail?.should be_false
    end

    it "defaults the class hooks a provider may override" do
      provider_class = ProviderSpecBareProvider
      models = {} of String => CrystalLLM::Model

      provider_class.thinking_off_control("model").should be_nil
      provider_class.cache_write_input_multiplier("model", "1h").should be_nil
      provider_class.models_dev_alias("model", models).should be_nil
      provider_class.models_dev_alias("model", models, FakeLLM.model).should be_nil
      provider_class.models_dev_model_id("model").should eq("model")
      provider_class.models_dev_provider_ids.should be_empty
      provider_class.model_required?(operation: "embed").should be_true
      provider_class.resolve_registry_id("model", CrystalLLM.models).should eq("model")
      provider_class.resolve_registry_id("model", CrystalLLM.models, CrystalLLM.config).should eq("model")
      provider_class.deployed_model_id("model").should be_nil
      provider_class.deployed_model_id("model", CrystalLLM.config).should be_nil
    end

    it "keeps the configuration it was built with and one connection" do
      config = FakeLLM.config
      provider = FakeLLM::Provider.new(config)

      provider.config.should be(config)
      provider.connection.should be(provider.connection)
    end

    it "explains what configuration is missing" do
      message = "Fake provider is not configured. Add this to your initialization:\n\n" \
                "CrystalLLM.configure do |config|\n" \
                "  config.fake_api_key = ENV[\"FAKE_API_KEY\"]?\n" \
                "end\n"
      error = expect_raises(CrystalLLM::ConfigurationError) do
        FakeLLM::Provider.new(CrystalLLM::Configuration.new)
      end
      error.message.should eq(message)
    end

    it "digests the parts of an account identity" do
      provider = spec_provider

      provider.spec_account_digest("https://api.example.com", "key")
        .should eq(Digest::SHA256.hexdigest("https://api.example.com\0key"))
      provider.spec_account_digest("a", nil, 3).should eq(Digest::SHA256.hexdigest("a\0\u00003"))
      fake_provider.account_identity.should eq(Digest::SHA256.hexdigest("http://127.0.0.1:9/v1\0fake-key"))
      fake_provider.account_identity.not_nil!.should_not contain("fake-key")
    end

    it "tells apart accounts behind a gateway by the request headers that reach it" do
      identity = ->(headers : Hash(String, String)) do
        config = FakeLLM.config
        config.request_headers = headers
        FakeLLM::Provider.new(config).account_identity.not_nil!
      end
      account = identity.call({"X-Gateway-Key" => "tenant-one"})

      account.should_not contain("tenant-one")
      identity.call({"x-gateway-key" => "tenant-one"}).should eq(account)
      identity.call({"X-Gateway-Key" => "tenant-two"}).should_not eq(account)
      identity.call({} of String => String).should_not eq(account)
    end

    it "compares providers by their settings" do
      provider = fake_provider("http://127.0.0.1:9/v2")
      other_config = FakeLLM.config("http://127.0.0.1:9/v2")
      other_config.request_timeout = 5

      provider.settings.should eq(["fake-key", "http://127.0.0.1:9/v2"])
      fake_provider.settings.should eq(["fake-key", nil])
      provider.same_credentials?(FakeLLM::Provider.new(other_config)).should be_true
      provider.same_credentials?(fake_provider).should be_false
      bare_provider.settings.should be_empty
    end

    it "reads a model id from a Model, a String, or nothing" do
      provider = spec_provider

      provider.spec_model_id_for(FakeLLM.model).should eq("fake-1")
      provider.spec_model_id_for("fake-2").should eq("fake-2")
      provider.spec_model_id_for(nil).should be_nil
    end
  end

  describe "providers without file support" do
    it "refuses every file operation" do
      provider = bare_provider
      CrystalLLM::Provider.register(:bare, ProviderSpecBareProvider)

      expect_raises(CrystalLLM::Error, "bare doesn't support file uploads") { provider.upload_file("file.txt") }
      expect_raises(CrystalLLM::Error, "doesn't support file uploads") { provider.find_file("id") }
      expect_raises(CrystalLLM::Error, "doesn't support file uploads") { provider.download_file("id") }
      expect_raises(CrystalLLM::Error, "doesn't support file uploads") { provider.list_file_uris("uri") }
    end
  end

  describe "#parse_error body shapes" do
    it "is nil for a body with nothing in it" do
      provider = fake_provider

      provider.parse_error(CrystalLLM::Transport::Response.new(status: 400, body: nil)).should be_nil
      provider.parse_error(http_response(400, "")).should be_nil
    end

    it "reads a string error field" do
      fake_provider.parse_error(json_response(%({"error": "flat error"}))).should eq("flat error")
    end

    it "reads the first string among the usual message fields" do
      provider = fake_provider

      provider.parse_error(json_response(%({"error": {"message": "nested"}}))).should eq("nested")
      provider.parse_error(json_response(%({"message": "top level"}))).should eq("top level")
      provider.parse_error(json_response(%({"detail": "detail field"}))).should eq("detail field")
    end

    it "reads the message of a detail object" do
      body = %({"detail": {"code": "subscription_required", "message": "Not available on this tier."}})

      fake_provider.parse_error(json_response(body)).should eq("Not available on this tier.")
    end

    it "reads a FastAPI detail array of validation errors" do
      body = %({"detail": [{"loc": ["body", "messages"], "msg": "field required"},
                           {"loc": ["body", "model"], "msg": "too long"}, "ignored", {"type": "missing"}]})

      fake_provider.parse_error(json_response(body))
        .should eq("body.messages: field required; body.model: too long")
    end

    it "stringifies a numeric msg in a FastAPI detail array" do
      body = %({"detail": [{"loc": ["body", "messages"], "msg": 422}]})

      fake_provider.parse_error(json_response(body)).should eq("body.messages: 422")
    end

    it "joins a list of errors" do
      body = %([{"error": "first"}, {"error": {"message": "second"}}])

      fake_provider.parse_error(json_response(body)).should eq("first. second")
    end

    it "ignores empty error shapes and stringifies scalar list entries" do
      body = %([null, "", {"error": []}, "second", {"message": "third"}])

      fake_provider.parse_error(json_response(body)).should eq("second. third")
      fake_provider.parse_error(json_response(%({"error": []}))).should be_nil
      fake_provider.parse_error(json_response(%([{"no_error": true}]))).should be_nil
    end

    # ruby_llm returns the body itself; here the base implementation
    # returns its text.
    it "passes a body it cannot interpret through" do
      fake_provider.parse_error(json_response("42")).should eq("42")
    end

    it "parses a JSON string body" do
      fake_provider.parse_error(http_response(400, %({"error":{"message":"parsed"}}))).should eq("parsed")
    end

    it "keeps an unparseable string body as text" do
      fake_provider.parse_error(http_response(400, "plain text failure")).should eq("plain text failure")
    end
  end

  # Crystal port addition.
  describe "#parse_error_code" do
    it "reads the code, status, or type under error, in that order" do
      provider = fake_provider

      provider.parse_error_code(json_response(%({"error": {"code": "rate_limited", "status": "S", "type": "t"}})))
        .should eq("rate_limited")
      provider.parse_error_code(json_response(%({"error": {"status": "RESOURCE_EXHAUSTED", "type": "t"}})))
        .should eq("RESOURCE_EXHAUSTED")
      provider.parse_error_code(json_response(%({"error": {"type": "invalid_request_error"}})))
        .should eq("invalid_request_error")
    end

    it "reads the code or type of the body" do
      provider = fake_provider

      provider.parse_error_code(json_response(%({"code": "bad_request", "type": "other"}))).should eq("bad_request")
      provider.parse_error_code(json_response(%({"type": "invalid"}))).should eq("invalid")
      provider.parse_error_code(json_response(%({"type": "error", "error": {"type": "overloaded_error"}})))
        .should eq("overloaded_error")
      provider.parse_error_code(json_response(%({"type": "error"}))).should be_nil
    end

    it "skips what is not a code" do
      provider = fake_provider

      provider.parse_error_code(json_response(%({"error": {"code": 404, "type": "not_found"}}))).should eq("not_found")
      provider.parse_error_code(json_response(%({"error": {"code": "has spaces"}, "code": "fallback"})))
        .should eq("fallback")
      provider.parse_error_code(json_response(%({"error": "flat", "message": "none"}))).should be_nil
    end

    it "reads the first object of a list and a JSON string body" do
      provider = fake_provider

      provider.parse_error_code(json_response(%(["text", {"code": "first"}, {"code": "second"}]))).should eq("first")
      provider.parse_error_code(json_response(%(["text"]))).should be_nil
      provider.parse_error_code(http_response(400, %({"error": {"code": "parsed"}}))).should eq("parsed")
    end

    it "is nil for a body with nothing in it or no structure" do
      provider = fake_provider

      provider.parse_error_code(http_response(400, "")).should be_nil
      provider.parse_error_code(http_response(400, "plain text failure")).should be_nil
      provider.parse_error_code(json_response("42")).should be_nil
    end
  end

  describe "provider registry partitions" do
    it "splits providers into local and remote" do
      CrystalLLM::Provider.register(:spec_local, SpecLocalProvider)
      CrystalLLM::Provider.register(:spec_alpha, SpecAlphaProvider)

      local, remote = CrystalLLM::Provider.providers.partition { |_, provider_class| provider_class.local? }

      local.map(&.first).should eq(["spec_local"])
      remote.map(&.last).all?(&.remote?).should be_true
      remote.map(&.first).should eq(%w[fake spec_alpha])
    end

    it "lists only providers the configuration can reach" do
      CrystalLLM::Provider.register(:spec_local, SpecLocalProvider)
      CrystalLLM::Provider.register(:spec_alpha, SpecAlphaProvider)
      config = FakeLLM.config

      CrystalLLM::Provider.configured_providers(config).should eq([FakeLLM::Provider])
      CrystalLLM::Provider.configured_remote_providers(config).should eq([FakeLLM::Provider])

      config.spec_local_api_base = "http://127.0.0.1:9"

      CrystalLLM::Provider.configured_providers(config).should eq([FakeLLM::Provider, SpecLocalProvider])
      CrystalLLM::Provider.configured_remote_providers(config).should eq([FakeLLM::Provider])
      CrystalLLM::Provider.configured_providers(CrystalLLM::Configuration.new).should be_empty
    end
  end

  # Everything below is a Crystal port addition: the operations upstream
  # reaches only through its concrete providers. Crystal type-checks only
  # what is called, so each entry point is called here.
  describe "chat operations" do
    model = FakeLLM.model

    it "completes through the resolved protocol" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, requests|
        message = provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: 0.5, model: model,
          max_output_tokens: 64)

        message.content.should eq("Hello")
        requests.first.resource.should eq("/v1/chat")
        requests.first.headers["Authorization"].should eq("Bearer fake-key")
        payload = JSON.parse(requests.first.body)
        payload["model"].should eq("fake-1")
        payload["temperature"].should eq(0.5)
        payload["max_output_tokens"].should eq(64)
      end
    end

    it "streams to a block or to on_chunk" do
      FakeLLM.with_server(FakeLLM.chunks("Hel", "lo")) do |provider, _|
        seen = [] of String?
        message = provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil,
          model: model) { |chunk| seen << chunk.content }

        message.content.should eq("Hello")
        seen.compact.should eq(%w[Hel lo])

        collected = [] of String?
        handler = ->(chunk : CrystalLLM::Chunk) { collected << chunk.content; nil }
        provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil, model: model,
          on_chunk: handler).content.should eq("Hello")
        collected.compact.should eq(%w[Hel lo])
      end
    end

    it "renders a request without sending it" do
      payload = fake_provider.render([FakeLLM.user("Hi")], tools: FakeLLM.tools(FakeLLM::Tool.new("lookup")),
        temperature: nil, model: model, max_output_tokens: 32)

      payload["model"].should eq("fake-1")
      payload["messages"].as_a.map(&.["content"]).should eq(["Hi"])
      payload["tools"].should eq(JSON.parse(%(["lookup"])))
      payload["max_output_tokens"].should eq(32)
    end

    it "counts tokens" do
      FakeLLM.with_server(FakeLLM.json({tokens: 7})) do |provider, requests|
        provider.count_tokens([FakeLLM.user("Hi")], model: model).should eq(7)
        provider.count_tokens([FakeLLM.user("Hi")], model: model, tools: FakeLLM.tools(FakeLLM::Tool.new("lookup")),
          protocol: "chat").should eq(7)

        requests.map(&.resource).should eq(["/v1/count_tokens", "/v1/count_tokens"])
        JSON.parse(requests.last.body)["tools"].should eq(JSON.parse(%(["lookup"])))
      end
    end

    it "does not hand the messages to protocol_for when counting tokens" do
      with_spec_provider(FakeLLM.json({tokens: 7})) do |provider, _|
        provider.count_tokens([FakeLLM.user("Hi")], model: model, citations: true).should eq(7)
      end

      ProviderSpecLog.requests.last.messages.should be_empty
      ProviderSpecLog.requests.last.citations?.should be_true
    end

    it "compacts through the resolved protocol" do
      headers = {"X-Trace" => "1"}

      summary = spec_provider.compact([FakeLLM.user("Hi"), FakeLLM.user("Again")], model: model, protocol: "ops",
        headers: headers)

      summary.content.should eq("summary")
      last_call.operation.should eq("compact")
      last_call.built_for.should eq("fake-1")
      last_call.arguments
        .should eq(%(messages: 2, headers: {"X-Trace":"1"}, before_request: 0, usage_recorder: false))
      expect_raises(CrystalLLM::Error, "Fake doesn't support manual compaction") do
        fake_provider.compact([FakeLLM.user("Hi")], model: model)
      end
    end

    it "asks the protocol whether it searches tools itself" do
      fake_provider.tool_search?(model).should be_false
      spec_provider.tool_search?(model).should be_false
      spec_provider.tool_search?(model, protocol: :ops).should be_true
      spec_provider("ops").tool_search?(model).should be_true
    end

    it "asks the protocol whether it takes a cache key" do
      fake_provider.cache_key?(model: model).should be_true
      fake_provider.cache_key?(model: model, protocol: "bare").should be_false
    end

    it "drops the caching options a fallback protocol has no use for" do
      caching = json_hash(%({"ttl": "1h", "scope": "team", "id": "cache_1"}))

      fake_provider.fallback_caching(caching, model: model).should eq(json_hash(%({"ttl": "1h", "id": "cache_1"})))
      fake_provider.fallback_caching(caching, model: model, protocol: "bare").should eq(caching)
    end

    it "preprocesses each message through the protocol" do
      messages = [FakeLLM.user("Hi"), CrystalLLM::Message.new(role: "assistant", content: "Hello")]
      handler = ->(_attachment : CrystalLLM::Attachment) { nil.as(CrystalLLM::Attachment?) }

      fake_provider.preprocess_messages(messages, model: model).should eq(messages)
      fake_provider.preprocess_messages(messages, model: model, protocol: "bare", unsupported_attachment: handler)
        .should eq(messages)
    end

    it "discards no upload when no attachment names one" do
      error = CrystalLLM::Error.new("file_1 was not found")

      fake_provider.discard_missing_uploads([FakeLLM.user("Hi")], error, model: model).should be_empty
      fake_provider.discard_missing_uploads([FakeLLM.user("Hi")], error, model: model, protocol: "bare")
        .should be_empty
    end

    it "asks the protocol for the error of a skipped tool call" do
      fake_provider.skipped_tool_call_error(tool_call, model: model).should be_nil
      spec_provider.skipped_tool_call_error(tool_call, model: model, protocol: "ops").should eq("skipped lookup")
    end

    it "builds the answer to a remote tool approval" do
      provider = fake_provider

      approved = provider.tool_approval_response(tool_call, approved: true, model: model)
      denied = provider.tool_approval_response(tool_call, approved: false, model: model, note: "Not today")

      approved.role.should eq("tool")
      approved.content.should eq("Approved")
      approved.tool_call_id.should eq("call_1")
      approved.raw_content.should eq(JSON.parse(
        %({"type": "approval", "id": "provider_call_1", "approved": true, "note": null})))
      denied.content.should eq("Not today")
      denied.raw_content.not_nil!["note"].should eq("Not today")
      expect_raises(CrystalLLM::Error, "Fake doesn't support remote tool approvals") do
        provider.tool_approval_response(tool_call, approved: true, model: model, protocol: "bare")
      end
    end

    it "lists models through the default protocol" do
      FakeLLM.with_server(FakeLLM.json({data: [{id: "fake-1"}]})) do |provider, requests|
        provider.list_models.map(&.id).should eq(["fake-1"])
        requests.first.method.should eq("GET")
        requests.first.resource.should eq("/v1/models")
      end
      expect_raises(CrystalLLM::Error, "ProviderSpecBareProvider doesn't support model listing") do
        bare_provider.list_models
      end
    end
  end

  describe "standalone operations" do
    model = FakeLLM.model("op-1")

    it "embeds through the real protocol" do
      FakeLLM.with_server(FakeLLM.json({model: "fake-embed", vectors: [[0.1, 0.2]], usage: {input: 2}})) do |provider, requests|
        embedding = provider.embed("hello", model: FakeLLM.model("fake-embed"), dimensions: 2)

        embedding.vectors.should eq([[0.1, 0.2]])
        requests.first.resource.should eq("/v1/embeddings")
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"model": "fake-embed", "input": "hello", "dimensions": 2})))
      end
    end

    it "delegates embed with every option" do
      options = json_hash(%({"encoding": "float"}))

      embedding = spec_provider.embed(["a", "b"], model: model, dimensions: 8, task_type: "retrieval",
        with: ["image.png"], provider_options: options)

      embedding.model.should eq("op-1")
      last_call.arguments.should eq(%(text: ["a", "b"], model: "op-1", dimensions: 8, task_type: "retrieval", ) +
                                    %(title: nil, with: ["image.png"], provider_options: {"encoding":"float"}))
    end

    it "refuses an embed option the protocol cannot carry" do
      expect_raises(ArgumentError, "ProviderSpec embed does not accept title") do
        spec_provider.embed("a", model: model, dimensions: nil, title: "Doc")
      end
      ProviderSpecLog.calls.should be_empty
    end

    it "passes no model id when there is no model" do
      spec_provider.embed("a", model: nil, dimensions: nil).model.should be_nil

      last_call.built_for.should be_nil
    end

    it "renders an embedding request" do
      spec_provider.render_embedding("hello", model: model, dimensions: 4)
        .should eq(json_hash(%({"model": "op-1", "input": "hello", "dimensions": 4})))
      spec_provider.render_embedding("hello", model: nil)
        .should eq(json_hash(%({"model": null, "input": "hello", "dimensions": null})))
      ProviderSpecLog.requests.map(&.operation).should eq(%w[embed embed])
    end

    it "delegates moderate" do
      moderation = spec_provider.moderate(["a", "b"], model: model, with: "image.png",
        provider_options: json_hash(%({"strict": true})))

      moderation.id.should eq("modr_1")
      last_call.arguments
        .should eq(%(input: ["a", "b"], model: "op-1", with: "image.png", provider_options: {"strict":true}))
    end

    it "delegates paint" do
      image = spec_provider.paint("a cat", model: model, size: "512x512", count: 1, with: "cat.png", mask: "mask.png",
        provider_options: json_hash(%({"quality": "high"})))

      image.as(CrystalLLM::Image).model.should eq("op-1")
      last_call.arguments.should eq(%(prompt: "a cat", model: "op-1", size: "512x512", count: 1, ) +
                                    %(with: "cat.png", mask: "mask.png", provider_options: {"quality":"high"}))
    end

    it "refuses several images from a protocol that paints one" do
      expect_raises(ArgumentError, "ProviderSpec paint does not accept count") do
        spec_provider.paint("a cat", model: model, size: nil, count: 2)
      end
    end

    it "delegates animate_later and find_video_job" do
      provider = spec_provider
      video = CrystalLLM::Video.new(url: "http://127.0.0.1:9/video.mp4")

      job = provider.animate_later("a storm", model: model, with: "frame.png", extend: video,
        provider_options: json_hash(%({"seconds": 4})))

      job.id.should eq("video_1")
      job.model.should eq("op-1")
      last_call.arguments.should eq(%(prompt: "a storm", model: "op-1", with: "frame.png", ) +
                                    %(extend: "CrystalLLM::Video", provider_options: {"seconds":4}))

      provider.animate_later(nil, model: model).id.should eq("video_1")
      found = provider.find_video_job("video_9", model: model)

      found.status.should eq("completed")
      last_call.arguments.should eq(%(id: "video_9", model: "op-1"))
      ProviderSpecLog.requests.map(&.operation).uniq!.should eq(["animate"])
    end

    it "delegates speak, with and without a block" do
      provider = spec_provider

      speech = provider.speak("hello", model: model, voice: "ash", format: "wav",
        provider_options: json_hash(%({"speed": 2})))

      String.new(speech.data).should eq("audio")
      last_call.arguments.should eq(%(input: "hello", model: "op-1", voice: "ash", format: "wav", ) +
                                    %(provider_options: {"speed":2}, streaming: false))

      chunks = [] of String
      provider.speak("hello", model: model, voice: nil, format: nil) { |chunk| chunks << String.new(chunk.data) }

      chunks.should eq(["au"])
      last_call.arguments.should end_with("streaming: true")

      handler = ->(chunk : CrystalLLM::SpeechChunk) { chunks << chunk.format; nil }
      provider.speak("hello", model: model, voice: nil, format: nil, on_chunk: handler)

      chunks.should eq(%w[au mp3])
    end

    it "delegates transcribe, merging the timestamp options under the caller's" do
      provider = spec_provider

      transcription = provider.transcribe("audio.mp3", model: model, language: "en", format: "json",
        timestamps: :word, speaker_references: ["ada.wav"], prompt: "Names", temperature: 0.1,
        provider_options: json_hash(%({"granularity": "word"})))

      transcription.text.should eq("transcript")
      last_call.arguments.should eq(
        %(audio_file: "audio.mp3", model: "op-1", language: "en", format: "json", speaker_names: nil, ) +
        %(speaker_references: ["ada.wav"], provider_options: {"timestamps":"word","granularity":"word",) +
        %("streaming":false}, prompt: "Names", temperature: 0.1, streaming: false))
    end

    it "streams a transcription to a block or to on_chunk" do
      provider = spec_provider
      deltas = [] of String?

      provider.transcribe("audio.mp3", model: model, language: nil, timestamps: "segment") do |chunk|
        deltas << chunk.delta
      end

      deltas.should eq(["tran"])
      last_call.arguments.should contain(%("streaming":true))
      last_call.arguments.should end_with("streaming: true")

      handler = ->(chunk : CrystalLLM::TranscriptionChunk) { deltas << chunk.type; nil }
      provider.transcribe("audio.mp3", model: model, language: nil, on_chunk: handler)

      deltas.should eq(%w[tran delta])
    end

    it "refuses named speakers on a protocol that cannot carry them" do
      provider = spec_provider

      expect_raises(ArgumentError, "ProviderSpec transcribe does not accept named_speakers") do
        provider.transcribe("audio.mp3", model: model, language: nil, speaker_names: ["Ada"])
      end
      provider.transcribe("audio.mp3", model: model, language: nil, speaker_names: [] of String)
        .text.should eq("transcript")
    end

    it "refuses timestamps on a protocol without them" do
      expect_raises(ArgumentError, "This transcription protocol does not support timestamps") do
        fake_provider.transcribe("audio.mp3", model: model, language: nil, timestamps: "word")
      end
    end

    it "delegates ocr" do
      spec_provider.ocr("scan.pdf", model: model, pages: [1, 2], provider_options: json_hash(%({"dpi": 300})))
        .model.should eq("op-1")

      last_call.arguments.should eq(%(file: "scan.pdf", model: "op-1", pages: [1, 2], provider_options: {"dpi":300}))
    end

    it "delegates rerank" do
      spec_provider.rerank("query", ["a", "b"], model: model, top_n: 1).model.should eq("op-1")

      last_call.arguments
        .should eq(%(query: "query", documents: ["a", "b"], model: "op-1", top_n: 1, provider_options: {}))
    end

    it "delegates judge to the protocol resolve_protocol names" do
      questions = JudgeSpec.questions(%({"safe": {"type": "probability", "instructions": "Is it safe?"}}))

      spec_provider.judge("text", questions: questions, model: model, with: "image.png").model.should eq("op-1")

      last_call.protocol.should eq("ProviderSpecJudges")
      last_call.arguments.should eq(%(input: "text", questions: {"safe":"Is it safe?"}, model: "op-1", ) +
                                    %(with: "image.png", provider_options: {}))
      ProviderSpecLog.requests.should be_empty
    end

    it "delegates tokenize" do
      spec_provider.tokenize("hello world", model: model).ids.should eq([1, 2])

      last_call.arguments.should eq(%(text: "hello world", model: "op-1"))
      ProviderSpecLog.requests.last.operation.should eq("tokenize")
    end

    it "delegates cache_content" do
      spec_provider.cache_content("long text", model: model, ttl: "1h", instructions: "Be brief", with: "doc.pdf")
        .name.should eq("caches/1")

      last_call.arguments.should eq(%(content: "long text", model: "op-1", ttl: "1h", ) +
                                    %(instructions: "Be brief", with: "doc.pdf"))
      ProviderSpecLog.requests.last.operation.should eq("cache")
    end

    it "finds, deletes, and extends a cache through the default protocol" do
      provider = spec_provider("ops")

      provider.find_cache("caches/1").name.should eq("caches/1")
      provider.delete_cache("caches/1").should be_true
      provider.extend_cache("caches/1", ttl: 600_i64).name.should eq("caches/1")

      ProviderSpecLog.calls.map(&.operation).should eq(%w[find_cache delete_cache extend_cache])
      ProviderSpecLog.calls.map(&.built_for).uniq!.should eq([nil])
      last_call.arguments.should eq(%(name: "caches/1", ttl: 600))
    end

    it "delegates research to the research protocol" do
      provider = spec_provider

      provider.research_later("What changed?", agent: "deep", with: "notes.txt").id.should eq("research_1")

      last_call.protocol.should eq("ProviderSpecResearch")
      last_call.arguments.should eq(%(prompt: "What changed?", agent: "deep", with: "notes.txt", ) +
                                    "provider_tools: nil, provider_options: {}")

      provider.find_research_job("research_7").id.should eq("research_7")

      last_call.arguments.should eq(%(id: "research_7"))
      expect_raises(CrystalLLM::Error, "research is not a protocol of Fake.") do
        fake_provider.find_research_job("research_7")
      end
    end

    it "names the provider and the operation a protocol does not support" do
      provider = fake_provider

      expect_raises(CrystalLLM::Error, "Fake doesn't support text tokenization") do
        provider.tokenize("hello", model: model)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support moderation") { provider.moderate("hello", model: model) }
      expect_raises(CrystalLLM::Error, "Fake doesn't support reranking") do
        provider.rerank("query", ["a"], model: model)
      end
      expect_raises(CrystalLLM::Error, "Fake doesn't support explicit content caching") do
        provider.find_cache("caches/1")
      end
    end
  end

  describe "batches" do
    it "creates a batch, naming the protocol that made it" do
      FakeLLM.with_server(FakeLLM.json({id: "batch_1", status: "running"})) do |provider, requests|
        batch = provider.create_batch([json_hash(%({"payload": {"model": "fake-1"}}))])

        batch.should eq(json_hash(
          %({"id": "batch_1", "raw_status": "running", "completed": false, "batch_protocol": "chat"})))
        requests.first.resource.should eq("/v1/batches")
        JSON.parse(requests.first.body)["requests"][0]["payload"]["model"].should eq("fake-1")
        provider.batches?.should be_true
      end
    end

    it "finds and cancels a batch" do
      replies = [FakeLLM.json({id: "batch_1", status: "done"}), FakeLLM.json({id: "batch_1", status: "cancelled"})]
      FakeLLM.with_server(replies) do |provider, requests|
        provider.find_batch("batch_1")["completed"].should eq(true)
        provider.cancel_batch("batch_1")["raw_status"].should eq("cancelled")

        requests.map(&.resource).should eq(["/v1/batches/batch_1", "/v1/batches/batch_1/cancel"])
        requests.map(&.method).should eq(%w[GET POST])
      end
    end

    it "reads results through the protocol named by name, by class, or by default" do
      results = FakeLLM.json({results: [{index: 0, body: {model: "fake-1", content: "Hi"}}]})
      FakeLLM.with_server(results) do |provider, requests|
        [nil, "chat", :chat, FakeLLM::Provider::ChatWithBatches, "bare", "unknown"].each do |protocol|
          lines = provider.batch_results("batch_1", batch_protocol: protocol)

          lines.map(&.index).should eq([0])
          lines.first.result.as(CrystalLLM::Message).content.should eq("Hi")
        end
        provider.batch_results("batch_1").size.should eq(1)
        requests.map(&.resource).uniq!.should eq(["/v1/batches/batch_1/results"])
      end
    end

    it "reads a batch status through the protocol" do
      provider = fake_provider

      provider.batch_status("cancelled", completed: true).should eq("cancelled")
      provider.batch_status("running", completed: false).should eq("pending")
      provider.batch_status("done", completed: true, batch_protocol: "chat").should eq("succeeded")
      provider.batch_status(nil, completed: false, batch_protocol: FakeLLM::Provider::ChatWithBatches)
        .should eq("pending")
    end

    it "refuses a protocol without batches" do
      provider = fake_provider

      expect_raises(CrystalLLM::Error, "fake doesn't support batch requests") do
        provider.batch_results("batch_1", batch_protocol: FakeLLM::Bare)
      end
      expect_raises(CrystalLLM::Error, "fake doesn't support batch requests") do
        provider.batch_status("done", completed: true, batch_protocol: FakeLLM::Bare)
      end
    end

    it "refuses every batch operation on a provider without batches" do
      CrystalLLM::Provider.register(:bare, ProviderSpecBareProvider)
      provider = bare_provider
      message = "bare doesn't support batch requests"

      provider.batches?.should be_false
      expect_raises(CrystalLLM::Error, message) { provider.create_batch([] of CrystalLLM::Protocol::Payload) }
      expect_raises(CrystalLLM::Error, message) { provider.find_batch("batch_1") }
      expect_raises(CrystalLLM::Error, message) { provider.cancel_batch("batch_1") }
      expect_raises(CrystalLLM::Error, message) { provider.batch_results("batch_1") }
      expect_raises(CrystalLLM::Error, message) { provider.batch_status("done", completed: true) }
    end

    it "names a batch protocol and looks one up by name" do
      provider = spec_provider

      provider.batch_protocol_name(ProviderSpecProvider::ChatWithBatches).should eq("chat")
      provider.batch_protocol_name(FakeLLM::Files).should be_nil
      provider.spec_batch_protocol_for_name("chat").should eq(ProviderSpecProvider::ChatWithBatches)
      provider.spec_batch_protocol_for_name(:ops).should be_nil
      provider.spec_batch_protocol_for_name("unknown").should be_nil
      provider.spec_resolve_batch_protocol(nil).should be_nil
      provider.spec_resolve_batch_protocol("chat").should eq(ProviderSpecProvider::ChatWithBatches)
      provider.spec_resolve_batch_protocol(:bare).should be_nil
      provider.spec_resolve_batch_protocol(FakeLLM::Bare).should eq(FakeLLM::Bare)
    end
  end

  describe "files" do
    it "uploads a file" do
      reply = FakeLLM.json({id: "file_1", filename: "note.txt", bytes: 5, purpose: "assistants"})
      FakeLLM.with_server(reply) do |provider, requests|
        file = provider.upload_file(IO::Memory.new("hello"), filename: "note.txt", purpose: "assistants",
          expires_in: 3600, content_type: "text/plain")

        file.id.should eq("file_1")
        file.provider.should eq("fake")
        file.filename.should eq("note.txt")
        file.byte_size.should eq(5)
        requests.first.resource.should eq("/v1/files")
        requests.first.headers["Content-Type"].should start_with("multipart/form-data")
        requests.first.body.should contain("hello")
        requests.first.body.should contain(%(filename="note.txt"))
        requests.first.body.should contain("assistants")
      end
    end

    it "refuses an upload option the protocol cannot carry" do
      FakeLLM.with_server(FakeLLM.json({id: "file_1"})) do |provider, requests|
        expect_raises(ArgumentError, "Fake upload does not accept uri") do
          provider.upload_file(IO::Memory.new("hello"), filename: "note.txt", uri: "gs://bucket/note.txt")
        end
        requests.should be_empty
      end
    end

    it "finds and downloads a file" do
      replies = [FakeLLM.json({id: "file_1", filename: "note.txt", bytes: 5}),
                 FakeLLM::Reply.new(body: "hello", content_type: "text/plain")]
      FakeLLM.with_server(replies) do |provider, requests|
        provider.find_file("file_1").filename.should eq("note.txt")
        provider.download_file("file_1").should eq("hello")

        requests.map(&.resource).should eq(["/v1/files/file_1", "/v1/files/file_1/content"])
      end
    end

    it "lists file URIs only where the protocol can" do
      expect_raises(CrystalLLM::Error, "fake doesn't support file listing") do
        fake_provider.list_file_uris("gs://bucket/")
      end
    end
  end

  describe ".answer_text" do
    it "reads the answer through the first protocol that marks one" do
      message = CrystalLLM::Message.new(role: "assistant", content: "draft",
        raw_content: JSON.parse(%({"answer": "final"})))

      FakeLLM::Provider.answer_text(message).should eq("final")
      FakeLLM::Provider.answer_text(CrystalLLM::Message.new(role: "assistant", content: "draft")).should be_nil
      ProviderSpecBareProvider.answer_text(message).should be_nil
    end
  end

  describe ".web_sources" do
    it "collects the sources each protocol reports" do
      calls = [
        CrystalLLM::ServerToolCall.new(type: "web_search", raw: json_hash("{}"),
          result: json_hash(%({"url": "https://example.com/a"}))),
        CrystalLLM::ServerToolCall.new(type: "web_search", raw: json_hash("{}"),
          result: json_hash(%({"url": "https://example.com/b"}))),
        CrystalLLM::ServerToolCall.new(type: "code", raw: json_hash("{}")),
      ]
      message = CrystalLLM::Message.new(role: "assistant", content: "Found", provider: "fake",
        server_tool_calls: calls)

      FakeLLM::Provider.web_sources(message).map(&.url).should eq(%w[https://example.com/a https://example.com/b])
      ProviderSpecBareProvider.web_sources(message).should be_empty
      message.web_sources.map(&.url).should eq(%w[https://example.com/a https://example.com/b])
    end
  end

  # Ports spec/ruby_llm/provider_capability_augmenters_spec.rb @ ruby_llm 2.3.0
  # as far as the base goes: every upstream example there tests the augmenter
  # of a shipped provider.
  describe ".capabilities" do
    it "answers with the provider's augmenter" do
      augmenter = ProviderSpecAugmented.capabilities.not_nil!
      modalities = json_hash(%({"input": ["text", "audio"], "output": ["text"]}))

      augmenter.augment(["function_calling"], model_id: "test", modalities: modalities)
        .should eq(%w[function_calling tool_choice transcription])
      augmenter.augment([] of String, model_id: nil, modalities: json_hash(%({"input": ["text"]})))
        .should be_empty
      ProviderSpecAugmented.new(CrystalLLM::Configuration.new).capabilities.should eq(ProviderSpecCapabilities)
    end
  end
end
