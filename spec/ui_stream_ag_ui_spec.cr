# ported from spec/ruby_llm/ui_stream_ag_ui_spec.rb @ ruby_llm 2.3.0
#
# The replies come from ChatSpec's scripted provider (see
# spec/support/ui_streams.cr). A message's `web_sources` come from its
# server tool calls there, where upstream stubs them.
require "./spec_helper"
require "./support/ui_streams"

private alias UI = UIStreamSpec
private alias UIStream = CrystalLLM::UIStream

private NO_PAYLOAD = {} of String => String

private def run_input(content = nil, resume = nil)
  messages = content ? [{id: "u1", role: "user", content: content}] : [] of String
  body = UI.object({threadId: "thread-1", runId: "run-1", messages: messages, tools: [] of String,
                    context: [] of String, state: NO_PAYLOAD, forwardedProps: NO_PAYLOAD})
  body["resume"] = UI.json(resume) if resume
  body
end

private def stream_for(chat, body) : UIStream
  UIStream.new(chat, input: UIStream.parse(body, format: :ag_ui))
end

private def resolve(question, payload)
  [UI.json({interruptId: question.id, status: "resolved", payload: payload})]
end

private def cancel(question)
  [{interruptId: question.id, status: "cancelled"}]
end

private def ask_for_refund : {CrystalLLM::Chat, Array(UI::Object)}
  chat = UI.chat(UI.calling(UI.tool_call("issue_refund", order_id: "42")), UI.text("Refunded."))
  chat.with_tools(UI::IssueRefund)
  {chat, UI.events(stream_for(chat, run_input("Refund order 42")))}
end

private def pending(chat) : CrystalLLM::Question
  questions = chat.pending_questions
  questions.size.should eq(1)
  questions.first
end

private def tool_results(chat) : Array(String?)
  chat.messages.select(&.tool_result?).map(&.content)
end

private def thinking(text : String) : CrystalLLM::Thinking?
  CrystalLLM::Thinking.build(text: text)
end

describe CrystalLLM::UIStream do
  before_each { UI.reset }

  describe "over AG-UI" do
    it "streams a reply as one run with a text message and its usage" do
      stream = stream_for(UI.chat(UI.text("Hello there")), run_input("Hi"))
      found = UI.events(stream)

      stream.headers["content-type"].should eq("text/event-stream")
      UI.types(found).should eq(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_CONTENT
        TEXT_MESSAGE_END RUN_FINISHED])
      found.first.should eq(UI.object({type: "RUN_STARTED", threadId: "thread-1", runId: "run-1"}))
      found.last.should eq(UI.object({type: "RUN_FINISHED", threadId: "thread-1", runId: "run-1",
                                      outcome: {type: "success"},
                                      usage: [{model: UI::MODEL, inputTokens: 1, outputTokens: 1}]}))
    end

    it "streams tool calls under the text that made them, with their results" do
      chat = UI.chat(UI.calling(UI.tool_call("weather", city: "Berlin")), UI.text("Sunny."))
      found = UI.events(stream_for(chat.with_tools(UI::Weather), run_input([{type: "text", text: "Weather?"}])))

      UI.types(found).should eq(%w[RUN_STARTED TOOL_CALL_START TOOL_CALL_ARGS TOOL_CALL_END TOOL_CALL_RESULT
        TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
      found[2]["delta"].should eq(%({"city":"Berlin"}))
      found[4]["content"].should eq("Sunny in Berlin")
    end

    it "puts each tool call under the text message of its response" do
      replies = [UI.calling(UI.tool_call("weather", city: "Berlin"), content: "Checking."),
                 UI.calling(UI.tool_call("weather", city: "Paris")), UI.reply("Sunny in both.")]
      scripted = replies.map do |reply|
        ->(call : ChatSpec::Call) do
          UI.chunk(call, ["Hmm"], thinking: true)
          content = reply.content.to_s
          UI.chunk(call, [content]) unless content.empty?
          reply
        end
      end
      ChatSpec.script(scripted)
      chat = ChatSpec.scripted_chat.with_tools(UI::Weather)

      found = UI.events(stream_for(chat, run_input("Weather in Berlin and Paris?")))
      text = found.find! { |event| event["type"] == "TEXT_MESSAGE_START" }["messageId"]
      reasoning = found.select { |event| event["type"] == "REASONING_START" }.map(&.["messageId"])
      parents = UI.pluck(found, "parentMessageId")

      parents.first.should eq(text)
      parents.last.should_not eq(text)
      reasoning.should_not contain(parents.last)
    end

    it "ends the run with an approval as an interrupt, after a snapshot of the messages" do
      chat, found = ask_for_refund
      approval = pending(chat)

      UI.types(found.last(2)).should eq(%w[MESSAGES_SNAPSHOT RUN_FINISHED])
      found[-2]["messages"].as_a.map(&.["role"]).should eq(%w[user assistant])
      found.last["outcome"].should eq(UI.json({
        type:       "interrupt",
        interrupts: [{id: approval.id, reason: "tool_call", toolCallId: approval.tool_call.try(&.id),
                      message: "Approve issue_refund?",
                      responseSchema: {type: "object", properties: {approved: {type: "boolean"}, reason: {type: "string"}},
                                       required: ["approved"]},
                      metadata: {"ag-ui:tool-execution": "server"}}],
      }))
    end

    it "runs an approved call when the next run resumes, with only its result" do
      chat, _found = ask_for_refund
      approval = pending(chat)

      found = UI.events(stream_for(chat, run_input(resume: resolve(approval, {approved: true}))))

      UI.runs.should eq(["42"])
      UI.types(found).should eq(%w[RUN_STARTED TOOL_CALL_RESULT TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT
        TEXT_MESSAGE_END RUN_FINISHED])
      {found[1]["toolCallId"], found[1]["content"]}.should eq({approval.tool_call.try(&.id), "Refunded 42"})
    end

    it "declines a call the person refuses, with their reason" do
      chat, _found = ask_for_refund
      decision = {approved: false, reason: "Shipped already"}

      found = UI.events(stream_for(chat, run_input(resume: resolve(pending(chat), decision))))

      UI.runs.should be_empty
      {found[1]["type"], found[1]["content"]}.should eq({"TOOL_CALL_RESULT", %({"error":"Shipped already"})})
    end

    it "declines a call whose interrupt the person cancels" do
      chat, _found = ask_for_refund
      UI.read(stream_for(chat, run_input(resume: cancel(pending(chat)))))

      UI.runs.should be_empty
      chat.pending_questions.should be_empty
    end

    it "ends the run with an error for an approval without a decision" do
      chat, _found = ask_for_refund
      body, error = UI.read_failing(stream_for(chat, run_input(resume: resolve(pending(chat), NO_PAYLOAD))))

      error.should be_a(ArgumentError)
      UI.events(body).last
        .should eq(UI.object({type: "RUN_ERROR", message: "An approval takes approved: true or false."}))
    end

    it "records none of a resume when one of its answers is refused" do
      calls = {UI.tool_call("issue_refund", order_id: "42"), UI.tool_call("issue_refund", order_id: "43")}
      chat = UI.chat(UI.calling(*calls), UI.reply("Refunded both.")).with_tools(UI::IssueRefund)
      UI.read(stream_for(chat, run_input("Refund orders 42 and 43")))
      first, second = chat.pending_questions

      expect_raises(ArgumentError, "An approval takes approved: true or false.") do
        UI.read(stream_for(chat, run_input(resume: resolve(first, {approved: true}) + resolve(second, NO_PAYLOAD))))
      end
      chat.pending_questions.map(&.id).should eq([first.id, second.id])

      UI.read(stream_for(chat, run_input(resume: resolve(first, {approved: true}) + resolve(second, {approved: true}))))
      UI.runs.should eq(%w[42 43])
    end

    it "asks a question as an interrupt and answers it from the resume" do
      chat = UI.chat(UI.calling(UI.tool_call("pick_seat")), UI.text("Booked.")).with_tools(UI::PickSeat)
      found = UI.events(stream_for(chat, run_input("Book me a seat")))
      question = pending(chat)

      interrupt = found.last["outcome"]["interrupts"][0]
      interrupt.as_h.reject("responseSchema").should eq(UI.object({
        id: question.id, reason: "input_required", message: "Window or aisle?", toolCallId: question.tool_call.try(&.id),
      }))
      interrupt["responseSchema"]["type"].should eq("object")
      interrupt["responseSchema"]["required"].should eq(["answer"])
      interrupt["responseSchema"]["properties"].should eq(UI.json({answer: {type: "string", enum: %w[window aisle]}}))

      later = UI.events(stream_for(chat, run_input(resume: resolve(question, {answer: "aisle"}))))
      later.find! { |event| event["type"] == "TOOL_CALL_RESULT" }["content"].should eq("Seat aisle")
    end

    it "declines a question whose interrupt the person cancels" do
      chat = UI.chat(UI.calling(UI.tool_call("pick_seat")), UI.text("No seat.")).with_tools(UI::PickSeat)
      UI.read(stream_for(chat, run_input("Book me a seat")))
      UI.read(stream_for(chat, run_input(resume: cancel(pending(chat)))))

      chat.pending_questions.should be_empty
      tool_results(chat).join.should_not contain("aisle")
    end

    it "sends the page a question asks the person to visit" do
      chat = UI.chat(UI.calling(UI.tool_call("connect")), UI.text("Done.")).with_tools(UI::Connect)
      interrupt = UI.events(stream_for(chat, run_input("Connect"))).last["outcome"]["interrupts"][0]
      UI.read(stream_for(chat, run_input(resume: resolve(pending(chat), {ok: true}))))

      interrupt["metadata"].should eq(UI.json({url: "https://example.com/connect"}))
      interrupt.as_h.has_key?("responseSchema").should be_false
      tool_results(chat).should eq(["Connected"])
    end

    it "refuses a run that leaves out a question the chat waits on, or names another" do
      chat, _found = ask_for_refund
      approval = resolve(pending(chat), {approved: true})
      other = [UI.json({interruptId: "call_other", status: "resolved", payload: {approved: true}})]

      body, error = UI.read_failing(stream_for(chat, run_input(resume: other)))
      error.should be_a(ArgumentError)
      [approval + other, approval * 2].each do |resume|
        expect_raises(ArgumentError) { UI.read(stream_for(chat, run_input(resume: resume))) }
      end

      found = UI.events(body)
      UI.types(found).should eq(%w[RUN_STARTED RUN_ERROR])
      found.last["message"].should eq("Answer every question the chat waits on, and only those, once each.")
      UI.runs.should be_empty
    end

    it "refuses a message while the chat waits on its questions" do
      chat, _found = ask_for_refund
      body, error = UI.read_failing(stream_for(chat, run_input("Never mind")))

      error.should be_a(ArgumentError)
      UI.events(body).last["message"].as_s.should start_with("The chat waits on answers to its questions")
      chat.messages.size.should eq(2)
    end

    it "announces the questions again to a run with no new input" do
      chat, _found = ask_for_refund
      found = UI.events(stream_for(chat, run_input))

      UI.types(found).should eq(%w[RUN_STARTED MESSAGES_SNAPSHOT RUN_FINISHED])
      found.last["outcome"]["type"].should eq("interrupt")
    end

    it "asks for the approval of a call a program made with its arguments" do
      run_code = UI.tool_call("run_code", code: "issue_refund")
      nested = UI.tool_call("issue_refund", order_id: "42")
      question = CrystalLLM::Question.new("answer", UI.object({message: "Approve?"}), id: "1", tool_call: nested,
        approval: true, asked_by: run_code)

      interrupt = UIStream::AGUI.interrupt(question)
      interrupt["id"].should eq("#{run_code.id}/1")
      interrupt["toolCallId"].should eq(run_code.id)
      interrupt["message"].should eq(%(Approve issue_refund({"order_id":"42"})?))
    end

    it "streams thinking as a reasoning message before the text" do
      chat = UI.chat(->(call : ChatSpec::Call) do
        UI.chunk(call, ["Hmm"], thinking: true)
        UI.chunk(call, ["Yes"])
        UI.reply("Yes", thinking: thinking("Hmm"))
      end)

      UI.types(UI.events(stream_for(chat, run_input("Sure?")))).should eq(
        %w[RUN_STARTED REASONING_START REASONING_MESSAGE_START REASONING_MESSAGE_CONTENT REASONING_MESSAGE_END
          REASONING_END TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
    end

    it "sends a reply's thinking and text when its model streamed none" do
      chat = UI.chat(UI.reply("Yes", thinking: thinking("Hmm")))
      found = UI.events(stream_for(chat, run_input("Sure?")))

      UI.pluck(found, "delta").should eq(%w[Hmm Yes])
      UI.types(found).should eq(
        %w[RUN_STARTED REASONING_START REASONING_MESSAGE_START REASONING_MESSAGE_CONTENT REASONING_MESSAGE_END
          REASONING_END TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
    end

    it "sends unstreamed text after a fallback and in later tool rounds, whatever streamed before" do
      chat = UI.chat(UI.failing("Hel"), UI.calling(UI.tool_call("weather", city: "Berlin"), content: "Let me look."),
        UI.reply("It is sunny.")).with_tools(UI::Weather).with_fallbacks("scripted-2")
      found = UI.events(stream_for(chat, run_input("Weather in Berlin?")))

      found.select { |event| event["type"] == "TEXT_MESSAGE_CONTENT" }.map(&.["delta"])
        .should eq(["Hel", "Let me look.", "It is sunny."])
    end

    it "lists the web pages the reply cites in a sources event, with the model in the usage" do
      citation = CrystalLLM::Citation.new(url: "https://ruby-lang.org", title: "Ruby")
      searches = %w[https://ruby-lang.org https://rubygems.org].map do |url|
        CrystalLLM::ServerToolCall.new(type: "search", raw: UI::Object.new, result: UI.json({url: url}))
      end
      chat = UI.chat(CrystalLLM::Message.new(role: :assistant, content: "Ruby.", citations: [citation, citation],
        model: UI::MODEL, provider: "scripted", server_tool_calls: searches))
      found = UI.events(stream_for(chat, run_input("What is Ruby?")))

      found.find! { |event| event["type"] == "CUSTOM" }.should eq(UI.object({
        type: "CUSTOM", name: "sources",
        value: [UI.json({url: "https://ruby-lang.org", title: "Ruby"}), UI.json({url: "https://rubygems.org"})],
      }))
      found.last["usage"].should eq(UI.json([{model: UI::MODEL}]))
    end

    it "ends with a CrystalLLM error's message and raises it again" do
      body, error = UI.read_failing(stream_for(UI.chat(CrystalLLM::RateLimitError.new("Slow down")), run_input("Hi")))

      error.should be_a(CrystalLLM::RateLimitError)
      UI.events(body).last.should eq(UI.object({type: "RUN_ERROR", message: "Slow down"}))
    end

    it "ends a cancelled run as cancelled" do
      stream = UIStream.new(UI.chat, format: :ag_ui) do |chunks|
        chunks.call(CrystalLLM::Chunk.new(role: :assistant, content: "Hel", index: 0))
        raise CrystalLLM::CancelledError.new
      end
      found = UI.events(stream)

      UI.types(found)
        .should eq(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
      found.last["outcome"].should eq(UI.json({type: "cancelled"}))
    end

    it "replaces the messages when a fallback model takes over a reply that streamed" do
      chat = UI.chat(UI.failing("Sor"), UI.text("Hello")).with_fallbacks("scripted-2")
      found = UI.events(stream_for(chat, run_input("Hi")))

      UI.types(found).should eq(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END MESSAGES_SNAPSHOT
        TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
      found[4]["messages"].should eq(UI.json([{id: "message-0", role: "user", content: "Hi"}]))
    end

    it "puts the tool calls of a fallback reply under a message of their own" do
      chat = UI.chat(UI.failing("Sor"), UI.calling(UI.tool_call("weather", city: "Berlin")), UI.reply("Sunny."))
      chat.with_tools(UI::Weather).with_fallbacks("scripted-2")
      found = UI.events(stream_for(chat, run_input("Weather in Berlin?")))
      failed = found.find! { |event| event["type"] == "TEXT_MESSAGE_START" }["messageId"]

      found.find! { |event| event["type"] == "TOOL_CALL_START" }["parentMessageId"].should_not eq(failed)
    end

    it "makes up ids for a run the app starts itself" do
      chat = UI.chat(UI.text("Hello"))
      found = UI.events(UIStream.new(chat, format: :ag_ui) { |stream| chat.ask("Hi", &stream) })

      found.first["threadId"].as_s.should match(/\A[0-9a-f]{8}-/)
      found.last["runId"].should eq(found.first["runId"])
    end

    describe "reading a run" do
      it "reads the text and files of the last user message" do
        content = [UI.json({type: "text", text: "Read this"}),
                   UI.json({type: "document", metadata: {filename: "notes.txt"},
                            source: {type: "data", value: Base64.strict_encode("Buy milk"), mimeType: "text/plain"}})]
        input = UIStream.parse(run_input(content), format: :ag_ui)

        {input.message, input.format}.should eq({"Read this", "ag_ui"})
        input.attachments.map { |file| {file.filename, file.content} }.should eq([{"notes.txt", "Buy milk"}])
      end

      it "reads a run that ends without a user message as one with no message" do
        body = run_input.merge({"messages" => UI.json([{id: "a1", role: "assistant", content: "Hi"}])})

        UIStream.parse(body, format: :ag_ui).message.should be_nil
        UIStream.parse(run_input([] of String), format: :ag_ui).message.should be_nil
      end

      it "refuses files at an address, data that is not Base64, and a body that is no run" do
        {
          {run_input([{type: "image", source: {type: "url", value: "http://169.254.169.254/"}}]),
           "Files must arrive as data sources."},
          {run_input([{type: "image", source: {type: "data", value: "!"}}]), "A file's data is not Base64."},
          {run_input(resume: [nil]), "Each resumed interrupt is an object with an interruptId."},
          {UI.object({messages: [] of String}), "The request is not an AG-UI run."},
          {UI.object({threadId: "thread-1"}), "The request is not an AG-UI run."},
        }.each do |body, message|
          expect_raises(ArgumentError, message) { UIStream.parse(body, format: :ag_ui) }
        end
      end
    end

    describe "messages for a page that reloads" do
      it "lists the transcript as AG-UI messages" do
        file = UI.attachment("Buy milk", "notes.txt", "text/plain")
        picture = CrystalLLM::Attachment.new("https://example.com/cat.png")
        call = CrystalLLM::ToolCall.new(id: "call_1", name: "weather", arguments: UI.object({city: "Berlin"}))
        chat = UI.chat
        chat.add_message(role: :user, content: "Hi")
        chat.add_message(role: :user, content: "Read these", attachments: [file, picture])
        chat.add_message(role: :user, content: nil, attachments: [file])
        chat.add_message(role: :assistant, content: nil, thinking: thinking("Check"), tool_calls: [call])
        chat.add_message(role: :tool, content: "Sunny", tool_call_id: "call_1")
        chat.add_message(role: :assistant, content: "Sunny.")
        chat.add_message(role: :system, content: "Be brief")

        UI.json(UIStream.messages(chat, format: :ag_ui)).should eq(JSON.parse(<<-JSON))
          [{"id": "message-0", "role": "user", "content": "Hi"},
           {"id": "message-1", "role": "user", "content": [
             {"type": "text", "text": "Read these"},
             {"type": "document", "metadata": {"filename": "notes.txt"},
              "source": {"type": "data", "value": "QnV5IG1pbGs=", "mimeType": "text/plain"}},
             {"type": "image", "metadata": {"filename": "cat.png"},
              "source": {"type": "url", "value": "https://example.com/cat.png", "mimeType": "image/png"}}]},
           {"id": "message-2", "role": "user", "content": [
             {"type": "document", "metadata": {"filename": "notes.txt"},
              "source": {"type": "data", "value": "QnV5IG1pbGs=", "mimeType": "text/plain"}}]},
           {"id": "message-3-reasoning", "role": "reasoning", "content": "Check"},
           {"id": "message-3", "role": "assistant", "toolCalls": [
             {"id": "call_1", "type": "function",
              "function": {"name": "weather", "arguments": "{\\"city\\":\\"Berlin\\"}"}}]},
           {"id": "message-4", "role": "tool", "toolCallId": "call_1", "content": "Sunny"},
           {"id": "message-5", "role": "assistant", "content": "Sunny."}]
          JSON
      end

      it "lists a response that only thought as its reasoning" do
        chat = UI.chat
        chat.add_message(role: :assistant, content: nil, thinking: thinking("Check"))

        UIStream.messages(chat, format: :ag_ui)
          .should eq([UI.object({id: "message-0-reasoning", role: "reasoning", content: "Check"})])
      end

      it "leaves a compaction summary out of the messages" do
        chat = UI.chat
        chat.add_message(role: :user, content: "Hi")
        chat.add_message(role: :assistant, content: "A summary of the talk",
          raw_content: UI.json({CrystalLLM::Message::COMPACTION => {kept: 0}}))

        chat.messages.count(&.compaction?).should eq(1)
        UIStream.messages(chat, format: :ag_ui)
          .should eq([UI.object({id: "message-0", role: "user", content: "Hi"})])
      end
    end
  end
end
