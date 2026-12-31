# ported from spec/ruby_llm/ui_stream_ai_sdk_spec.rb @ ruby_llm 2.3.0
#
# The replies come from ChatSpec's scripted provider (see
# spec/support/ui_streams.cr).
#
# Tested on hand-built questions and messages, on the encoder, instead of
# through a chat: the calls a sandboxed program makes, and the result of a
# background call an earlier reply made. A compaction summary is recorded
# with `Chat#add_completion` rather than by a client-side `Chat#compact`.
#
# Not ported: `each` without a block returning an Enumerator, which a Crystal
# captured block has no counterpart of.
#
# The last group is Crystal-only: writing to an IO and to the response of an
# HTTP::Server, and streaming for a persisted record.
require "http/server"
require "./spec_helper"
require "./support/ui_streams"

private alias UI = UIStreamSpec
private alias UIStream = CrystalLLM::UIStream

private NO_INPUT = {} of String => String

private def user_message(text : String, files = [] of UI::Object) : UI::Object
  parts = [UI.json({type: "text", text: text})] + files.map { |file| UI.json(file) }
  UI.object({messages: [{id: "u1", role: "user", parts: parts}]})
end

private def assistant_message(*parts) : UI::Object
  UI.object({messages: [{id: "a1", role: "assistant", parts: parts.to_a.map { |part| UI.json(part) }}]})
end

private def stream_for(chat, body) : UIStream
  UIStream.new(chat, input: UIStream.parse(body, format: :ai_sdk))
end

private def data_file(url : String) : UI::Object
  UI.object({type: "file", mediaType: "text/plain", url: url})
end

private def pending(chat) : CrystalLLM::Question
  questions = chat.pending_questions
  questions.size.should eq(1)
  questions.first
end

private def call_id(question) : String
  question.tool_call.try(&.id) || raise "The question has no call"
end

# The request a page sends after it changed parts of its last message, which
# the block returns changed, or nil to leave one as it is.
private def continuation(chat, & : UI::Object -> UI::Object?) : UI::Object
  history = UI.json(UIStream.messages(chat, format: :ai_sdk)).as_a
  last = history.last.as_h
  parts = last["parts"].as_a.map { |part| (yield part.as_h) || part.as_h }
  UI.object({messages: history[0...-1] + [UI.json(last.merge({"parts" => UI.json(parts)}))]})
end

private def respond(part : UI::Object, approved : Bool, reason : String? = nil) : UI::Object?
  approval = part["approval"]?.try(&.as_h) || return
  approval = approval.merge(UI.object({approved: approved}))
  approval["reason"] = JSON::Any.new(reason) if reason
  part.merge(UI.object({state: "approval-responded", approval: approval}))
end

private def decision(chat, approved : Bool, reason : String? = nil) : UI::Object
  continuation(chat) { |part| respond(part, approved, reason) }
end

private def question_answer(chat, fields) : UI::Object
  continuation(chat) { |part| part.merge(UI.object(fields)) if part["toolName"]? == "question" }
end

private def approval_part(question, approved)
  {type: "tool-x", toolCallId: call_id(question), input: NO_INPUT, state: "approval-responded",
   approval: {id: question.id, approved: approved}}
end

private def question_part(question, state : String, value : String)
  part = UI.object({type: "dynamic-tool", toolName: "question", toolCallId: question.id, input: NO_INPUT, state: state})
  part[state == "output-error" ? "errorText" : "output"] = JSON::Any.new(value)
  part
end

# A chat that waits on the approval of a refund, and then answers *reply*.
private def refund_chat(reply : String = "Refunded.") : CrystalLLM::Chat
  chat = UI.chat(UI.calling(UI.tool_call("issue_refund", order_id: "42")), UI.text(reply))
  chat.with_tools(UI::IssueRefund)
  UI.read(stream_for(chat, user_message("Refund order 42")))
  chat
end

private def seat_chat(reply : String = "Done.") : CrystalLLM::Chat
  chat = UI.chat(UI.calling(UI.tool_call("pick_seat")), UI.text(reply)).with_tools(UI::PickSeat)
  UI.read(stream_for(chat, user_message("Book me a seat")))
  chat
end

# A chat that waits on an approval and on a question.
private def refund_and_seat : {CrystalLLM::Chat, CrystalLLM::Question, CrystalLLM::Question}
  chat = UI.chat(UI.calling(UI.tool_call("issue_refund", order_id: "42"), UI.tool_call("pick_seat")))
  chat.with_tools(UI::IssueRefund, UI::PickSeat)
  UI.read(stream_for(chat, user_message("Refund and seat")))
  approvals, questions = chat.pending_questions.partition(&.approval?)
  {chat, approvals.first, questions.first}
end

private def tool_results(chat) : String
  chat.messages.select(&.tool_result?).map(&.content).join
end

private def thinking(text : String) : CrystalLLM::Thinking?
  CrystalLLM::Thinking.build(text: text)
end

private def fail_once(streamed : Bool) : Array(String)
  chat = UI.chat(UI.failing(streamed ? "Hel" : nil), UI.text("Hel")).with_fallbacks("scripted-2")
  UI.types(UI.events(stream_for(chat, user_message("Hi"))))
end

# A question of a call that a program of *run_code* made.
private def nested_approval(run_code : CrystalLLM::ToolCall) : CrystalLLM::Question
  id = "#{run_code.id}/1"
  call = CrystalLLM::ToolCall.new(id: id, name: "issue_refund", arguments: UI.object({order_id: "42"}))
  CrystalLLM::Question.new("answer", UI.object({message: "Approve?"}), id: "1", tool_call: call, approval: true,
    asked_by: run_code)
end

private def encoder(body : UI::Object? = nil) : UIStream::AISDK
  UIStream::AISDK.new(body.try { |given| UIStream.parse(given, format: :ai_sdk) })
end

# The state of a chat whose calls another process runs.
private class Elsewhere < CrystalLLM::Chat::ToolCallState
  def running_elsewhere?(tool_call : CrystalLLM::ToolCall) : Bool
    true
  end
end

# The least a persistence library's record answers.
private class SpecRecord
  include CrystalLLM::Agent::ChatRecord

  record Row, id : Int32, to_llm : CrystalLLM::Message

  getter to_llm : CrystalLLM::Chat
  getter asked = [] of String?
  property protocol : String? = nil
  @assume_model_exists = false

  def initialize(@to_llm)
  end

  def assume_model_exists=(value : Bool)
    @assume_model_exists = value
  end

  def messages : Array(Row)
    to_llm.messages.map_with_index(101) { |message, id| Row.new(id, message) }
  end

  def persisted? : Bool
    true
  end

  def model_id : String?
    to_llm.model_id
  end

  def provider : String?
    "scripted"
  end

  def with_instructions(instructions : String?, *, append : Bool,
                        cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool)
    self
  end

  def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
    true
  end

  def ask(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil,
          &block : CrystalLLM::Chunk ->) : CrystalLLM::Message
    asked << message.as?(String)
    to_llm.ask(message.as?(String), with: attachments, &block)
  end
end

# A record that keeps its questions and decisions, which its chat does not
# know until the record carries them over, and that another process may run.
private class DecidingRecord < SpecRecord
  getter decided = [] of String
  property running_elsewhere = false

  def pending_questions : Array(CrystalLLM::Question)
    running_elsewhere ? [] of CrystalLLM::Question : to_llm.pending_questions.reject { |question| decided.includes?(question.id) }
  end

  def waiting? : Bool
    running_elsewhere || to_llm.waiting?
  end

  def answer(question : CrystalLLM::Question | String, value : JSON::Any?, values : Hash(String, JSON::Any)) : self
    decided << (question.is_a?(String) ? question : question.id)
    to_llm.answer(question, value, values)
    self
  end

  def decline(question : CrystalLLM::Question | CrystalLLM::ToolCall | String, note = nil) : self
    decided << question.as(CrystalLLM::Question).id
    to_llm.decline(question, note)
    self
  end

  # Leaves the run to the other process.
  def ask(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil,
          &block : CrystalLLM::Chunk ->) : CrystalLLM::Message?
    running_elsewhere ? nil : super(message, with: attachments, &block)
  end
end

describe CrystalLLM::UIStream do
  before_each { UI.reset }

  describe "over the AI SDK's protocol" do
    it "streams a reply as one assistant message with its usage" do
      stream = stream_for(UI.chat(UI.text("Hello there")), user_message("Hi"))
      body = UI.read(stream)
      found = UI.events(body)

      stream.headers["content-type"].should eq("text/event-stream")
      stream.headers["x-vercel-ai-ui-message-stream"].should eq("v1")
      body.should end_with("data: [DONE]\n\n")
      UI.types(found).should eq(%w[start start-step text-start text-delta text-delta text-end finish-step finish])
      UI.pluck(found, "delta").join.should eq("Hello there")
      found.last.should eq(UI.object({type: "finish", finishReason: "stop",
                                      messageMetadata: {model: UI::MODEL, usage: {inputTokens: 1, outputTokens: 1}}}))
    end

    it "runs the chat only once it is read" do
      chat = UI.chat(UI.text("Hello there"))
      stream = stream_for(chat, user_message("Hi"))
      chat.messages.should be_empty
      UI.registered_callbacks(chat).should eq(0)

      UI.events(stream).last["type"].should eq("finish")
      chat.messages.last.content.should eq("Hello there")
    end

    it "carries an entity tag of its own, which keeps middleware from reading the reply first" do
      stream = stream_for(UI.chat, user_message("Hi"))
      tags = Array.new(2) { stream.headers["etag"] }

      tags.each(&.should(match(/\A"[0-9a-f-]+"\z/)))
      tags.uniq.size.should eq(2)
    end

    it "gives each model response its own step, with the tool call and its result between them" do
      chat = UI.chat(UI.calling(UI.tool_call("weather", city: "Berlin")), UI.text("It is sunny."))
      found = UI.events(stream_for(chat.with_tools(UI::Weather), user_message("Weather in Berlin?")))
      call = chat.messages.find!(&.tool_call?).tool_calls.first

      UI.types(found).should eq(
        %w[start start-step tool-input-start tool-input-available tool-output-available finish-step
          start-step text-start text-delta text-delta text-delta text-end finish-step finish])
      found[3].should eq(UI.object({type: "tool-input-available", toolCallId: call.id, toolName: "weather",
                                    input: {city: "Berlin"}}))
      found[4].should eq(UI.object({type: "tool-output-available", toolCallId: call.id, output: "Sunny in Berlin"}))
    end

    it "shows a call that waits inside a program, and asks for its approval" do
      question = nested_approval(UI.tool_call("run_code", code: "issue_refund"))
      found = encoder.finish([question], [] of UIStream::Entry)

      found[0...3].should eq([
        UI.object({type: "tool-input-start", toolCallId: question.id, toolName: "issue_refund"}),
        UI.object({type: "tool-input-available", toolCallId: question.id, toolName: "issue_refund",
                   input: {order_id: "42"}}),
        UI.object({type: "tool-approval-request", approvalId: question.id, toolCallId: question.id}),
      ])
    end

    it "shows a call that waits inside a program to a page that reloads" do
      run_code = UI.tool_call("run_code", code: "issue_refund")
      question = nested_approval(run_code)
      entries = [UIStream::Entry.new("message-0", UI.calling(run_code))]
      found = UIStream::AISDK.messages(entries, [question], denied: ->(_ids : Array(String)) { [] of String })

      UI.json(found.last["parts"].as_a.last).should eq(UI.json({
        type: "tool-issue_refund", toolCallId: question.id, input: {order_id: "42"}, state: "approval-requested",
        approval: {id: question.id},
      }))
    end

    {true => "tool-output-available", false => "tool-output-denied"}.each do |approved, type|
      it "ends a call inside a program with #{type}" do
        question = nested_approval(UI.tool_call("run_code", code: "issue_refund"))
        input = UIStream.parse(user_message("Hi"), format: :ai_sdk)
        input.decided[question.id] = approved
        input.decided["a call of its own"] = approved

        settled = UIStream::AISDK.new(input).finish([] of CrystalLLM::Question, [] of UIStream::Entry)
        UI.types(settled).should eq([type, "finish"])
        settled.first["toolCallId"].should eq(question.id)
        settled.first.has_key?("output").should eq(approved)

        UI.types(UIStream::AISDK.new(input).finish([question], [] of UIStream::Entry)).should_not contain(type)
      end
    end

    it "notes no decision on a call that was decided elsewhere first" do
      chat = UI.chat(UI.calling(UI.tool_call("issue_refund", order_id: "42"))).with_tools(UI::GuardedRefund)
      UI.read(stream_for(chat, user_message("Refund order 42")))
      request = decision(chat, true)
      input = UIStream.parse(request, format: :ai_sdk)
      # Another process declines the call after this one looked.
      looks = 0
      UI.resolver = -> { (looks += 1) > 1 ? false : nil }

      input.apply(chat)
      input.decided.values.should_not contain(true)
    end

    it "asks for approval, then runs the tool once the person approves" do
      chat = UI.chat(UI.calling(UI.tool_call("issue_refund", order_id: "42")), UI.text("Refunded."))
      chat.with_tools(UI::IssueRefund)
      found = UI.events(stream_for(chat, user_message("Refund order 42")))
      question = pending(chat)

      found.last(2).should eq([
        UI.object({type: "tool-approval-request", approvalId: question.id, toolCallId: call_id(question)}),
        UI.object({type: "finish", finishReason: "tool-calls",
                   messageMetadata: {model: UI::MODEL, usage: {inputTokens: 1, outputTokens: 1}}}),
      ])

      found = UI.events(stream_for(chat, decision(chat, true)))
      UI.runs.should eq(["42"])
      found.should contain(UI.object({type: "tool-output-available", toolCallId: call_id(question),
                                      output: "Refunded 42"}))
      chat.messages.last.content.should eq("Refunded.")
    end

    it "tells the front end a declined call was denied" do
      chat = refund_chat("Not refunded.")
      id = call_id(pending(chat))
      found = UI.events(stream_for(chat, decision(chat, false, "Shipped already")))

      UI.runs.should be_empty
      found.should contain(UI.object({type: "tool-output-denied", toolCallId: id}))
      tool_results(chat).should eq(%({"error":"Shipped already"}))

      reloaded = UIStream.messages(CrystalLLM::Agent.new(chat: chat), format: :ai_sdk)
      reloaded.last["parts"].as_a.should contain(UI.json({
        type: "tool-issue_refund", toolCallId: id, input: {order_id: "42"}, state: "output-denied",
        approval: {id: id, approved: false},
      }))
    end

    it "tells a page that approved a call another page declined first that the call failed" do
      chat = refund_chat("Not refunded.")
      question = pending(chat)
      request = decision(chat, true)
      chat.decline(question)
      found = UI.events(stream_for(chat, request))

      UI.runs.should be_empty
      found.should contain(UI.object({type: "tool-output-error", toolCallId: call_id(question),
                                      errorText: tool_results(chat)}))
    end

    it "tells the front end a call declined on the server was denied, in a run the app starts itself" do
      chat = refund_chat("Not refunded.")
      question = pending(chat)
      chat.decline(question)
      found = UI.events(UIStream.new(chat, format: :ai_sdk) { |stream| chat.complete(&stream) })

      found.should contain(UI.object({type: "tool-output-denied", toolCallId: call_id(question)}))
    end

    {false => [] of String, true => ["42"]}.each do |first, runs|
      it "keeps the first of two decisions on one approval, #{first ? "an approval" : "a decline"}" do
        chat = refund_chat
        request = decision(chat, first)
        parts = request["messages"].as_a.last["parts"].as_a
        parts << UI.json(respond(parts.last.as_h, !first))
        found = UI.events(stream_for(chat, request))

        UI.runs.should eq(runs)
        UI.types(found).should contain(first ? "tool-output-available" : "tool-output-error")
      end
    end

    it "sends a tool's question as a question tool call, and answers it with the front end's output" do
      chat = UI.chat(UI.calling(UI.tool_call("pick_seat")), UI.text("You have a window seat."))
      chat.with_tools(UI::PickSeat)
      found = UI.events(stream_for(chat, user_message("Book me a seat")))
      question = pending(chat)

      found.should contain(UI.object({
        type: "tool-input-available", toolCallId: question.id, toolName: "question", dynamic: true,
        input: {message: "Window or aisle?", toolCallId: call_id(question), toolName: "pick_seat",
                fields: [{name: "answer", type: "string", required: true, choices: %w[window aisle],
                          choice_titles: {window: "window", aisle: "aisle"}}]},
      }))

      request = question_answer(chat, {state: "output-available", output: "window"})
      UI.events(stream_for(chat, request)).should contain(UI.object({
        type: "tool-output-available", toolCallId: call_id(question), output: "Seat window",
      }))
    end

    it "answers a question with several fields by name, as a tool that needs the browser asks" do
      chat = UI.chat(UI.calling(UI.tool_call("user_location")), UI.text("You are in Berlin."))
      chat.with_tools(UI::UserLocation)
      UI.read(stream_for(chat, user_message("Where am I?")))
      id = call_id(pending(chat))

      request = question_answer(chat, {state: "output-available", output: {latitude: 52.52, longitude: 13.4}})
      UI.events(stream_for(chat, request)).should contain(UI.object({
        type: "tool-output-available", toolCallId: id, output: {latitude: 52.52, longitude: 13.4},
      }))
    end

    it "declines a question with the front end's error text as the note" do
      chat = seat_chat
      UI.read(stream_for(chat, question_answer(chat, {state: "output-error", errorText: "No preference"})))
      tool_results(chat).should contain("No preference")
    end

    it "ends the stream with an error for an answer the question cannot take" do
      chat = seat_chat
      request = assistant_message(question_part(pending(chat), "output-available", "middle"))
      body, error = UI.read_failing(stream_for(chat, request))

      error.should be_a(ArgumentError)
      error.message.to_s.should contain("not one of the choices")
      UI.events(body).last["errorText"].as_s.should contain("not one of the choices")
    end

    describe "the result of a call an earlier reply made" do
      run_tests = CrystalLLM::ToolCall.new(id: "tests", name: "run_tests")
      refund = CrystalLLM::ToolCall.new(id: "refund", name: "issue_refund", arguments: UI.object({order_id: "42"}))
      result = CrystalLLM::Message.new(role: :tool, content: "All green", tool_call_id: "tests")
      user = CrystalLLM::Message.new(role: :user, content: "Go on")

      it "follows the call, sent again in a step of its own, when the person sent a message" do
        messages = [UI.calling(run_tests), user, result]
        stream = encoder(user_message("How did it go?"))
        stream.continue(messages)

        found = stream.tool_result(result, messages: messages, denied: false)
        found.should eq([
          UI.object({type: "start-step"}),
          UI.object({type: "tool-input-start", toolCallId: "tests", toolName: "run_tests"}),
          UI.object({type: "tool-input-available", toolCallId: "tests", toolName: "run_tests", input: NO_INPUT}),
          UI.object({type: "tool-output-available", toolCallId: "tests", output: "All green"}),
        ])
        UI.types(stream.reply(UI.reply("Passed."))).first(2).should eq(%w[finish-step start-step])
      end

      it "follows its call again only when the turn the page continues did not make it" do
        refunded = CrystalLLM::Message.new(role: :tool, content: "Refunded", tool_call_id: "refund")
        messages = [UI.calling(run_tests), user, UI.calling(refund), refunded, result]
        stream = encoder(assistant_message({type: "text", text: "x"}))
        stream.continue(messages[0..2])

        UI.types(stream.tool_result(refunded, messages: messages, denied: false)).should eq(%w[tool-output-available])
        UI.types(stream.tool_result(result, messages: messages, denied: false))
          .should eq(%w[start-step tool-input-start tool-input-available tool-output-available])
      end

      it "comes alone when a queued message joins the turn the page continues" do
        messages = [user, UI.calling(run_tests)]
        stream = encoder(assistant_message({type: "text", text: "x"}))
        stream.continue(messages)

        UI.types(stream.tool_result(result, messages: messages + [user], denied: false))
          .should eq(%w[tool-output-available])
      end

      it "comes alone in the turn a block continues, and follows the call when a block asks the next question" do
        messages = [user, UI.calling(run_tests)]

        UI.types(encoder.tool_result(result, messages: messages, denied: false)).should eq(%w[tool-output-available])
        UI.types(encoder.tool_result(result, messages: messages + [user], denied: false))
          .should eq(%w[start-step tool-input-start tool-input-available tool-output-available])
      end

      it "comes alone for a call the same stream sent, though a queued message joined since" do
        stream = encoder(user_message("Run the tests"))
        reply = UI.calling(run_tests)
        stream.reply(reply)

        UI.types(stream.tool_result(result, messages: [user, reply, user], denied: false))
          .should eq(%w[tool-output-available])
      end
    end

    it "records none of the decisions in a request when one answer is refused, and says why" do
      chat, approval, question = refund_and_seat
      request = assistant_message(approval_part(approval, true), question_part(question, "output-available", "middle"))
      body, error = UI.read_failing(stream_for(chat, request))

      error.should be_a(ArgumentError)
      UI.events(body).last["errorText"].as_s.should contain("middle")
      UI.runs.should be_empty
      chat.pending_questions.map(&.id).sort.should eq([approval.id, question.id].sort)
    end

    it "hides an ArgumentError the app's approval resolver raises" do
      chat = UI.chat(UI.calling(UI.tool_call("issue_refund", order_id: "42"))).with_tools(UI::GuardedRefund)
      UI.read(stream_for(chat, user_message("Refund order 42")))
      request = decision(chat, true)
      UI.resolver = -> { raise ArgumentError.new("approvals table missing") }
      body, error = UI.read_failing(stream_for(chat, request))

      error.should be_a(ArgumentError)
      UI.events(body).last.should eq(UI.object({type: "error", errorText: "An error occurred."}))
    end

    it "keeps a decision to the kind of question it answers" do
      chat, approval, question = refund_and_seat
      ids = [approval.id, question.id].sort

      [assistant_message(approval_part(question, false), question_part(approval, "output-error", "No")),
       assistant_message(approval_part(question, true), question_part(approval, "output-available", "yes"))].each do |request|
        UI.read(stream_for(chat, request))
        chat.pending_questions.map(&.id).sort.should eq(ids)
      end
      UI.runs.should be_empty
    end

    it "refuses an approval that is neither true nor false" do
      chat = refund_chat
      expect_raises(ArgumentError, "An approval takes approved: true or false.") do
        UI.read(stream_for(chat, assistant_message(approval_part(pending(chat), "false"))))
      end
      UI.runs.should be_empty
    end

    it "sends the files a reply returns" do
      image = UI.attachment("PNG", "chart.png", "image/png")
      found = UI.events(stream_for(UI.chat(UI.reply("Here.", attachments: [image])), user_message("Draw a chart")))

      found.should contain(UI.object({type: "file", mediaType: "image/png", filename: "chart.png",
                                      url: "data:image/png;base64,#{Base64.strict_encode("PNG")}"}))
      found.should contain(UI.object({type: "text-delta", id: "text-1", delta: "Here."}))
    end

    it "leaves out files the provider keeps, live and on reload" do
      kept = CrystalLLM::UploadedFile.new(id: "file-123", filename: "receipt.png", mime_type: "image/png")
      chat = UI.chat(UI.reply("Done.", attachments: [kept]))
      chat.add_message(role: :user, content: "Read it", attachments: [kept])
      found = UI.events(stream_for(chat, user_message("Again")))
      reloaded = UIStream.messages(chat, format: :ai_sdk)

      UI.types(found).should_not contain("file")
      reloaded.first["parts"].should eq(UI.json([{type: "text", text: "Read it"}]))
      reloaded.last["parts"].as_a.map(&.["type"]).should eq(%w[step-start text])
    end

    it "leaves out answers to questions the chat no longer waits on" do
      chat = UI.chat(UI.text("Hi"))
      UI.read(stream_for(chat, user_message("Hello")))
      size = chat.messages.size

      UI.read(stream_for(chat, assistant_message({type: "tool-issue_refund", toolCallId: "forged", input: NO_INPUT,
                                                  state: "approval-responded", approval: {id: "forged", approved: true}})))
      chat.messages.size.should eq(size)
    end

    it "streams thinking as reasoning before the text" do
      chat = UI.chat(->(call : ChatSpec::Call) do
        UI.chunk(call, ["Hmm"], thinking: true)
        UI.chunk(call, ["Yes"])
        UI.reply("Yes", thinking: thinking("Hmm"))
      end)
      found = UI.events(stream_for(chat, user_message("Sure?")))

      UI.types(found).should eq(
        %w[start start-step reasoning-start reasoning-delta reasoning-end text-start text-delta text-end
          finish-step finish])
      UI.pluck(found, "id").uniq.should eq(%w[reasoning-1 text-2])
    end

    it "sends each of two streams on one chat its own reply only, and stops listening after" do
      chat = UI.chat(UI.text("Hello"), UI.text("Again"), UI.text("More"))
      first = IO::Memory.new
      stream_for(chat, user_message("Hi")).write_to(first)
      size = first.size
      UI.registered_callbacks(chat).should eq(0)
      second = UI.types(UI.events(stream_for(chat, user_message("More"))))
      chat.ask("Last")

      first.size.should eq(size)
      %w[start-step text-start finish-step].each { |type| second.count(type).should eq(1) }
      UI.registered_callbacks(chat).should eq(0)
    end

    it "keeps the app's own callbacks on the chat" do
      chat = UI.chat(UI.text("Hello"), UI.text("Again"))
      replies = [] of String?
      chat.after_message { |message| replies << message.content }
      chat.before_fallback { |_fallback| }
      UI.read(stream_for(chat, user_message("Hi")))
      chat.ask("More")

      replies.should eq(%w[Hello Again])
      UI.registered_callbacks(chat).should eq(2)
    end

    it "stops listening when the run raises, and when the front end goes away" do
      chat = UI.chat(CrystalLLM::RateLimitError.new("Slow down"), UI.text("One two three"))
      expect_raises(CrystalLLM::RateLimitError) { UI.read(stream_for(chat, user_message("Hi"))) }
      UI.registered_callbacks(chat).should eq(0)

      stream_for(chat, user_message("Count")).each do |text|
        raise IO::Error.new("closed stream") if text.includes?("text-delta")
      end
      chat.messages.last.cancelled?.should be_true
      UI.registered_callbacks(chat).should eq(0)
    end

    it "sends nothing for a copy of the chat made during the run, while it runs or after" do
      chat = UI.chat(UI.text("Hello"), UI.text("Again"), UI.text("Bye"), UI.text("Late"))
      copies = [] of CrystalLLM::Chat
      stream = UIStream.new(chat, format: :ai_sdk) do |chunks|
        chat.ask("Hi", &chunks)
        copies << chat.dup
        copies.first.ask("More")
        chat.ask("Last", &chunks)
      end
      body = IO::Memory.new
      stream.write_to(body)
      size = body.size
      copy = copies.first

      copy.messages.last.content.should eq("Again")
      UI.registered_callbacks(copy).should eq(0)
      copy.ask("Later")
      body.size.should eq(size)
      UI.pluck(UI.events(body.to_s), "delta").join.should eq("HelloBye")
      UI.registered_callbacks(chat).should eq(0)
    end

    it "leaves a compaction summary out, live and on reload" do
      chat = UI.chat(UI.text("Hi"))
      summary = UI.reply("A summary of the talk", raw_content: UI.json({CrystalLLM::Message::COMPACTION => {kept: 0}}))
      stream = UIStream.new(chat, format: :ai_sdk) do |chunks|
        chat.ask("Again", &chunks)
        chat.add_completion(summary)
      end
      found = UI.events(stream)

      chat.messages.count(&.compaction?).should eq(1)
      UI.pluck(found, "delta").join.should eq("Hi")
      UI.types(found).count("start-step").should eq(1)
      UIStream.messages(chat, format: :ai_sdk).to_json.should_not contain("A summary")
    end

    it "tells a page that approved a declined call that it failed, in a run the app answers itself" do
      chat = refund_chat("Not refunded.")
      question = pending(chat)
      input = UIStream.parse(decision(chat, true), format: :ai_sdk)
      chat.decline(question)
      stream = UIStream.new(chat, input: input) do |chunks|
        input.apply(chat)
        chat.complete(&chunks)
      end

      found = UI.events(stream).find! { |event| event["type"] == "tool-output-error" }
      found["toolCallId"].should eq(call_id(question))
    end

    it "lists the web pages the reply cites as sources" do
      citation = CrystalLLM::Citation.new(url: "https://ruby-lang.org", title: "Ruby")
      chat = UI.chat(CrystalLLM::Message.new(role: :assistant, content: "Ruby.", citations: [citation, citation],
        model: UI::MODEL, finish_reason: :max_tokens))
      found = UI.events(stream_for(chat, user_message("What is Ruby?")))

      found.last.should eq(UI.object({type: "finish", finishReason: "length", messageMetadata: {model: UI::MODEL}}))
      found.select { |event| event["type"] == "source-url" }.should eq([
        UI.object({type: "source-url", sourceId: "source-1", url: "https://ruby-lang.org", title: "Ruby"}),
      ])
    end

    it "ends with the error's message and raises it again" do
      chat = UI.chat(CrystalLLM::RateLimitError.new("Slow down"))
      body, error = UI.read_failing(stream_for(chat, user_message("Hi")))

      error.should be_a(CrystalLLM::RateLimitError)
      UI.events(body).last.should eq(UI.object({type: "error", errorText: "Slow down"}))
      body.should end_with("data: [DONE]\n\n")
    end

    it "hides the message of an error that is not CrystalLLM's" do
      body, error = UI.read_failing(UIStream.new(UI.chat, format: :ai_sdk) { raise "secret table missing" })

      error.message.should eq("secret table missing")
      UI.events(body).last.should eq(UI.object({type: "error", errorText: "An error occurred."}))
    end

    it "aborts when the chat is cancelled" do
      stream = UIStream.new(UI.chat, format: :ai_sdk) { raise CrystalLLM::CancelledError.new }
      UI.types(UI.events(stream)).should eq(%w[start abort])
    end

    it "cancels the chat when the front end goes away" do
      chat = UI.chat(UI.text("One two three four"))
      writes = 0
      stream_for(chat, user_message("Count")).each do
        writes += 1
        raise IO::Error.new("closed stream") if writes == 3
      end

      writes.should eq(3)
      chat.messages.last.cancelled?.should be_true
    end

    it "leaves the chat alone when the front end is gone before it starts" do
      chat = UI.chat(UI.text("Hello"))
      stream_for(chat, user_message("Hi")).each { raise IO::Error.new("closed stream") }
      chat.messages.should be_empty
    end

    it "leaves the next question alone when only the last frame fails" do
      chat = UI.chat(UI.text("Hello"), UI.text("Again"))
      stream_for(chat, user_message("Hi")).each do |text|
        raise IO::Error.new("closed stream") if text.includes?("[DONE]")
      end
      chat.ask("More").content.should eq("Again")
    end

    it "runs the chat with a block, which streams through the block it receives" do
      chat = UI.chat(UI.calling(UI.tool_call("weather", city: "Berlin")), UI.text("Sunny.")).with_tools(UI::Weather)
      types = UI.types(UI.events(UIStream.new(chat, format: :ai_sdk) { |chunks| chat.ask("Weather?", &chunks) }))

      types.should contain("tool-output-available")
      types.should contain("text-delta")
    end

    it "finishes a run that asked the model nothing without usage" do
      UI.events(UIStream.new(UI.chat, format: :ai_sdk) { }).last
        .should eq(UI.object({type: "finish", finishReason: "other"}))
    end

    it "leaves the messages a queue adds to the turn out of the reply" do
      chat = UI.chat(UI.text("Both done."))
      chat.queue("Also check Paris")
      found = UI.events(stream_for(chat, user_message("Check Berlin")))

      chat.messages.map(&.content).should eq(["Also check Paris", "Check Berlin", "Both done."])
      UI.types(found).count("start-step").should eq(1)
    end

    it "sends a reply's thinking when its model streamed none" do
      chat = UI.chat(UI.reply("Yes", thinking: thinking("Hmm")))
      found = UI.events(stream_for(chat, user_message("Sure?"))).select(&.has_key?("delta"))

      found.map { |event| {event["type"], event["delta"]} }
        .should eq([{"reasoning-delta", "Hmm"}, {"text-delta", "Yes"}])
    end

    it "starts the step again when a fallback model takes over a reply that streamed" do
      fail_once(streamed: true).should eq(
        %w[start start-step text-start text-delta reset-step text-start text-delta text-end finish-step finish])
    end

    it "keeps the step when the failed model streamed nothing" do
      fail_once(streamed: false).should eq(
        %w[start start-step text-start text-delta text-end finish-step finish])
    end

    it "sends a reply's text when its model streamed none, after a fallback and after a tool round" do
      chat = UI.chat(UI.failing("Checking"), UI.calling(UI.tool_call("weather", city: "Berlin"), content: "Checking"),
        UI.reply("Sunny.")).with_tools(UI::Weather).with_fallbacks("scripted-2")

      UI.pluck(UI.events(stream_for(chat, user_message("Weather?"))), "delta").should eq(%w[Checking Checking Sunny.])
    end

    it "says so when another request is answering the chat" do
      chat = UI.chat.with_tools(UI::Weather)
      chat.tool_call_state = Elsewhere.new
      chat.add_message(role: :user, content: "Weather?")
      chat.add_message(UI.calling(UI.tool_call("weather", city: "Berlin")))

      UI.events(UIStream.new(chat, format: :ai_sdk) { }).last.should eq(UI.object({
        type: "error", errorText: "Another request is answering this chat. Reload the page to see its reply.",
      }))
    end

    describe "reading the request" do
      it "reads the text and the files of the newest user message" do
        file = data_file("data:text/plain;base64,#{Base64.strict_encode("Buy milk")}")
          .merge({"filename" => JSON::Any.new("notes.txt")})
        input = UIStream.parse(user_message("Read this", [file]).to_json, format: :ai_sdk)

        {input.format, input.message}.should eq({"ai_sdk", "Read this"})
        input.attachments.map { |read| {read.filename, read.mime_type, read.content} }
          .should eq([{"notes.txt", "text/plain", "Buy milk"}])
      end

      it "reads the one message a front end that sends only the newest one sends" do
        body = IO::Memory.new({message: user_message("Hi")["messages"][0]}.to_json)
        UIStream.parse(body, format: :ai_sdk).message.should eq("Hi")
      end

      {
        "data:text/plain,Buy%20milk"                        => "Buy milk",
        "data:text/plain,C++%20guide"                       => "C++ guide",
        "data:text/plain;charset=UTF-8,Buy%20milk"          => "Buy milk",
        "data:text/plain;charset=UTF-8;base64,QnV5IG1pbGs=" => "Buy milk",
        "data:text/plain,one, two"                          => "one, two",
      }.each do |url, content|
        it "reads #{url}" do
          UIStream.parse(user_message("", [data_file(url)]), format: :ai_sdk).attachments.map(&.content)
            .should eq([content])
        end
      end

      it "refuses data that is not Base64, and takes a file's type from its URL" do
        expect_raises(ArgumentError, "A file's data is not Base64.") do
          UIStream.parse(user_message("", [data_file("data:text/plain;base64,!")]), format: :ai_sdk)
        end
        file = data_file("data:text/plain,Buy").reject("mediaType")
        UIStream.parse(user_message("", [file]), format: :ai_sdk).attachments.map(&.mime_type).should eq(["text/plain"])
      end

      it "reads a message with no text as none" do
        input = UIStream.parse(user_message(""), format: :ai_sdk)
        input.message.should be_nil
        input.inspect.should contain("ai_sdk")
      end

      it "refuses files at an address, which CrystalLLM would fetch" do
        expect_raises(ArgumentError, "Files must arrive as data: URLs.") do
          UIStream.parse(user_message("Look", [data_file("http://169.254.169.254/latest")]), format: :ai_sdk)
        end
      end

      it "refuses a body that is not a conversation" do
        {
          "nope"                                           => /not JSON/,
          ""                                               => /not JSON/,
          "{}"                                             => /no messages/,
          "[]"                                             => /not a JSON object/,
          "null"                                           => /not a JSON object/,
          %({"messages":[{"role":"user","parts":[null]}]}) => /must be an object/,
          %({"messages":[{"role":"system"}]})              => /"system" message/,
        }.each do |body, message|
          expect_raises(ArgumentError, message) { UIStream.parse(body, format: :ai_sdk) }
        end
        expect_raises(ArgumentError, /Unknown UI stream/) { UIStream.parse("{}", format: :ag_wire) }
        expect_raises(ArgumentError, /Unknown UI stream/) { UIStream.parse("{}", format: nil) }
      end

      it "ignores parts that answer nothing" do
        request = assistant_message(
          {type: "tool-issue_refund", toolCallId: "c1", state: "approval-responded", input: NO_INPUT},
          {type: "dynamic-tool", toolName: "lookup", toolCallId: "c2", state: "output-available", input: NO_INPUT,
           output: "yes"},
          {type: "dynamic-tool", toolName: "question", toolCallId: "c3", state: "input-available", input: NO_INPUT},
          {type: "tool-lookup", toolCallId: "c4", state: "output-available", input: NO_INPUT, output: "no"})

        UIStream.parse(request, format: :ai_sdk).answers.should be_empty
      end
    end

    describe "messages for a page that reloads" do
      it "keeps the files a reply returned and the pages it searched" do
        chat = UI.chat
        chat.add_message(role: :user, content: "Chart it")
        search = CrystalLLM::ServerToolCall.new(type: "search", raw: UI::Object.new,
          result: UI.json({url: "https://ruby-lang.org"}))
        chat.add_message(role: :assistant, content: "Here.", provider: "scripted", server_tool_calls: [search],
          attachments: [UI.attachment("PNG", "chart.png", "image/png")])
        parts = UIStream.messages(chat, format: :ai_sdk).last["parts"].as_a

        parts.map(&.["type"]).should eq(%w[step-start text source-url file])
        parts[2]["url"].should eq("https://ruby-lang.org")
      end

      it "keeps files, thinking, and cited pages" do
        chat = UI.chat
        chat.add_message(role: :user, content: nil, attachments: [UI.attachment("Buy milk", "notes.txt", "text/plain")])
        chat.add_message(role: :assistant, content: "Noted.", thinking: thinking("A list"),
          citations: [CrystalLLM::Citation.new(title: "notes.txt"),
                      CrystalLLM::Citation.new(url: "https://ruby-lang.org")])
        messages = UIStream.messages(chat, format: :ai_sdk)

        messages.first["parts"].should eq(UI.json([{type: "file", mediaType: "text/plain", filename: "notes.txt",
                                                    url: "data:text/plain;base64,QnV5IG1pbGs="}]))
        messages.last["parts"].as_a.map(&.["type"]).should eq(%w[step-start reasoning text source-url])
      end

      it "reads a tool's output as the JSON object or array it holds" do
        UIStream::AISDK.output("42").should eq("42")
        UIStream::AISDK.output(%({"a":1})).should eq(UI.json({a: 1}))
        UIStream::AISDK.output("[1]").should eq(UI.json([1]))
        UIStream::AISDK.output(nil).raw.should be_nil
      end

      it "groups a turn into one assistant message, with a step for each response" do
        chat = UI.chat(UI.calling(UI.tool_call("weather", city: "Berlin")), UI.reply("It is sunny."))
        chat.with_tools(UI::Weather).ask("Weather in Berlin?")
        call = chat.messages.find!(&.tool_call?).tool_calls.first
        messages = UIStream.messages(chat, format: :ai_sdk)

        messages.map(&.["role"]).should eq(%w[user assistant])
        messages.map(&.["id"]).should eq(%w[message-0 message-1])
        messages.last["parts"].should eq(UI.json([
          UI.json({type: "step-start"}),
          UI.json({type: "tool-weather", toolCallId: call.id, input: {city: "Berlin"}, state: "output-available",
                   output: "Sunny in Berlin"}),
          UI.json({type: "step-start"}),
          UI.json({type: "text", text: "It is sunny.", state: "done"}),
        ]))
      end

      it "keeps an approval and a question the chat waits on" do
        chat, approval, question = refund_and_seat
        parts = UIStream.messages(chat, format: :ai_sdk).last["parts"].as_a

        waiting = parts.find! { |part| part["type"] == "tool-issue_refund" }
        {waiting["state"], waiting["approval"]}.should eq({"approval-requested", UI.json({id: approval.id})})
        {parts.last["toolName"], parts.last["toolCallId"]}.should eq({"question", question.id})
      end
    end
  end

  describe "writing to an IO" do
    it "streams to the response of an HTTP server, with the headers" do
      chat = UI.chat(UI.text("Hello there"))
      server = HTTP::Server.new do |http|
        input = UIStream.parse(http.request.body, format: :ai_sdk)
        UIStream.new(chat, input: input).write_to(http.response)
      end
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      begin
        response = HTTP::Client.post("http://#{address}/", body: user_message("Hi").to_json)
        response.headers["content-type"].should eq("text/event-stream")
        response.headers["x-vercel-ai-ui-message-stream"].should eq("v1")
        response.headers["etag"]?.should_not be_nil
        UI.pluck(UI.events(response.body), "delta").join.should eq("Hello there")
      ensure
        server.close
      end
    end

    it "leaves the chat alone when the IO is closed before it starts" do
      chat = UI.chat(UI.text("Hello"))
      reader, writer = IO.pipe
      reader.close
      stream_for(chat, user_message("Hi")).write_to(writer)
      chat.messages.should be_empty
    end
  end

  describe "for a persisted record" do
    it "runs the record's own ask, and names messages by the ids of its rows" do
      record = SpecRecord.new(UI.chat(UI.text("Hello")))
      UI.pluck(UI.events(stream_for(record, user_message("Hi"))), "delta").should eq(["Hello"])

      record.asked.should eq(["Hi"])
      UIStream.messages(record, format: :ai_sdk).map(&.["id"]).should eq(%w[101 102])
      UIStream.messages(record, format: :ag_ui).map(&.["id"]).should eq(%w[101 102])
    end

    {true, false}.each do |approved|
      it "gives the record the person's #{approved ? "approval" : "decline"}, and shows the questions it keeps" do
        record = DecidingRecord.new(refund_chat)
        question = pending(record)
        parts = UIStream.messages(record, format: :ai_sdk).last["parts"].as_a
        parts.count(&.["state"]?.==("approval-requested")).should eq(1)
        body = decision(record, approved: approved)

        found = UI.events(stream_for(record, body))

        record.decided.should eq([question.id])
        UI.types(found).should contain(approved ? "tool-output-available" : "tool-output-denied")
        UI.runs.should eq(approved ? ["42"] : [] of String)
      end
    end

    it "asks the record, not its chat, what a page that reloads waits on" do
      record = DecidingRecord.new(refund_chat)
      record.decided << pending(record).id

      parts = UIStream.messages(record, format: :ai_sdk).last["parts"].as_a

      parts.none?(&.["state"]?.==("approval-requested")).should be_true
    end

    it "says so when the record leaves the run to another process" do
      record = DecidingRecord.new(UI.chat)
      record.running_elsewhere = true

      found = UI.events(stream_for(record, user_message("Hi")))

      UI.types(found).should eq(%w[start error])
      found.last["errorText"].should eq(UIStream::BUSY)
    end

    it "gives the answers to the record an agent is bound to" do
      record = DecidingRecord.new(refund_chat)
      agent = CrystalLLM::Agent.new(chat: record)
      question = pending(record)

      UI.read(stream_for(agent, decision(record, approved: true)))

      record.decided.should eq([question.id])
      UI.runs.should eq(["42"])
    end
  end
end
