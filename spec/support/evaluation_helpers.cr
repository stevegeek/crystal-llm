# Helpers for the Evaluation specs. `EvalSpec.with_judge_server(replies)`
# answers judgments (FakeOps' `POST judgments`) for "judge-1", a decision
# model of the "fakeops" provider, while the chat models of `ChatSpec`
# ("fake-1", ...) stay in the registry:
#
#     EvalSpec.with_judge_server(EvalSpec.judgment(correct: 0.85)) do |requests|
#       report = MyEvaluation.run(dataset: cases)
#       FakeOps.body(requests.first)["questions"]
#     end
require "./chat_helpers"
require "./fake_operations"

module EvalSpec
  JUDGE_MODEL = "judge-1"

  # A decision model of the fakeops provider, priced as FakeOps' models.
  def self.judgment_model : CrystalLLM::Model
    CrystalLLM::Model.new(JSON.parse(%({"id": "#{JUDGE_MODEL}", "name": "#{JUDGE_MODEL}", "provider": "fakeops",
      "modalities": {"input": ["text"], "output": ["judgment"]},
      "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}}}})).as_h)
  end

  # Makes the chat models of `ChatSpec` and the decision model the registry.
  def self.registry! : Nil
    models = ChatSpec::MODELS.map { |id| FakeLLM.model(id) } + [judgment_model]
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(models)
    CrystalLLM::Models.reset!
  end

  # A judgment reply answering each named question with its probability.
  def self.judgment(*, input : Int32 = 80, output : Int32 = 1, **answers : Float64) : FakeLLM::Reply
    judgment(answers.to_h.transform_keys(&.to_s), input: input, output: output)
  end

  # :ditto:
  def self.judgment(answers : Hash(String, Float64), *, input : Int32 = 80, output : Int32 = 1) : FakeLLM::Reply
    FakeLLM.json({
      model:   JUDGE_MODEL,
      answers: answers.transform_values { |probability| {type: "probability", probability: probability} },
      usage:   {input: input, output: output},
    })
  end

  # Runs the FakeOps server for judgments, configures the chat models too,
  # and yields the requests it receives.
  def self.with_judge_server(*replies : FakeLLM::Reply, & : Array(TransportSpec::Request) ->) : Nil
    FakeOps.with_server(replies.to_a) do |requests|
      ChatSpec.configure(CrystalLLM.config.fake_api_base) if CrystalLLM.config.fake_api_key.nil?
      registry!
      yield requests
    end
  end

  # Chat replies from a FakeLLM server and judgments from a FakeOps one.
  def self.with_servers(chat : Array(FakeLLM::Reply), judgments : Array(FakeLLM::Reply),
                        & : Array(TransportSpec::Request), Array(TransportSpec::Request) ->) : Nil
    ChatSpec.with_server(chat) do |chat_requests|
      FakeOps.with_server(judgments) do |judgment_requests|
        registry!
        yield chat_requests, judgment_requests
      end
    end
  end
end

module EvalSpec
  # Runs a FakeLLM server that grades: a request with a schema (the
  # reviewer's) is answered with *verdict* for every criterion the schema
  # requires (nil answers `{}`, *status* other than 200 an error, and 0 a
  # connection dropped in the middle of the body), any other
  # chat request (the task's) with *answer*, and embeddings with one vector
  # and 3 input tokens. With *tool_call*, the reviewer first calls that tool
  # (12 input and 4 output tokens). Configures the chat models and yields
  # the requests received so far.
  def self.with_reviewer_server(*, verdict : String? = "pass", reason : String = "The answer satisfies the criterion.",
                                input : Int32 = 100, output : Int32 = 20, status : Int32 = 200,
                                answer : String = "Hello", answer_input : Int32 = 9, answer_output : Int32 = 2,
                                tool_call : String? = nil, & : Array(TransportSpec::Request) ->) : Nil
    log = [] of Array(TransportSpec::Request)
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      request = log.first[count - 1]
      payload = JSON.parse(request.body)
      required = payload["schema"]?.try(&.["schema"]?).try(&.["required"]?)
      if required && status == 0
        context.response.content_type = "application/json"
        context.response.content_length = 1000
        context.response.print(%({"partial"))
        context.response.flush
        raise IO::Error.new("Connection dropped")
      end
      reply = if request.resource.ends_with?("/embeddings")
                FakeLLM.json({model: payload["model"]?, vectors: [[0.1, 0.2]], usage: {input: 3}})
              elsif required && status != 200
                FakeLLM.error(status, "Evaluator unavailable")
              elsif required && tool_call && payload["messages"].as_a.none? { |message| message["role"] == "tool" }
                FakeLLM.message(nil, tool_calls: [ChatSpec.tool_call("call_1", tool_call)], input: 12, output: 4,
                  finish_reason: "tool_calls")
              elsif required
                verdicts = verdict.try { |value| required.as_a.to_h { |name| {name.as_s, {verdict: value, reason: reason}} } }
                FakeLLM.message((verdicts || {} of String => String).to_json, input: input, output: output)
              else
                FakeLLM.message(answer, input: answer_input, output: answer_output)
              end
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) do |base, requests|
      log << requests
      ChatSpec.configure("#{base}/v1")
      registry!
      yield requests
    end
  end

  # The reviewer requests among *requests*: the chat requests with a schema.
  def self.reviews(requests : Array(TransportSpec::Request)) : Array(TransportSpec::Request)
    requests.select { |request| request.resource.ends_with?("/chat") && ChatSpec.payload(request)["schema"]? }
  end

  # The criteria each reviewer request asked for.
  def self.criteria(requests : Array(TransportSpec::Request)) : Array(Array(String))
    reviews(requests).map { |request| ChatSpec.payload(request)["schema"]["schema"]["required"].as_a.map(&.as_s) }
  end

  # The evidence a reviewer request carried: its last message, as JSON.
  def self.evidence(request : TransportSpec::Request) : JSON::Any
    JSON.parse(ChatSpec.payload(request)["messages"].as_a.last["content"].as_s)
  end
end
