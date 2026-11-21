require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

# ported from spec/ruby_llm/chat_citations_spec.rb @ ruby_llm 2.2.3
# The live examples of the Anthropic context run against the scripted
# provider ("with scripted/scripted-1"): they check what the chat hands the
# provider and keeps from its answer, not a provider's citation format. The
# OpenAI example answers from a local server.
# Not ported:
# - waits on Anthropic port: "cites PDF documents with page numbers" and
#   "cites documents a tool returns" (their provider-neutral part is
#   covered by the scripted examples).
# - waits on Bedrock port: every example of the two Bedrock contexts.
# - waits on Gemini port: "returns grounding citations when search is
#   enabled" (Gemini and Vertex AI).
# - waits on OpenRouter port: "returns search result citations" (OpenRouter).
# - live only, a provider's citation format with no recorded response:
#   the Perplexity and Cohere contexts, and "returns url citations when web
#   search is enabled" (OpenAI search model).
module ChatCitationsSpec
  FACTS = "#{__DIR__}/fixtures/ruby.txt"

  class KnowledgeBase < CrystalLLM::Tool
    description "Searches the company knowledge base"
    parameter :query, description: "What to look for"

    def self.tool_name : String
      "knowledge_base"
    end

    def execute(query : String)
      CrystalLLM::SearchResults.new(
        title: "Ruby Facts",
        url: "https://example.com/ruby-facts",
        text: "The Ruby programming language was created by Yukihiro Matsumoto in 1993."
      )
    end
  end

  CONTENT = "Ruby was created by Yukihiro Matsumoto in 1993."

  def self.cited_answer(content : String = CONTENT, **citation) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: "scripted-1", input_tokens: 1,
      output_tokens: 1, citations: [CrystalLLM::Citation.new(**citation)])
  end

  def self.document_citation : NamedTuple
    {cited_text: "Ruby was created by Yukihiro Matsumoto", title: "ruby.txt", source_index: 0, start_index: 0,
     end_index: 38, text: CONTENT[0...38]}
  end

  RESPONSE = %({"id": "resp_1", "object": "response", "model": "gpt-5.6-luna", "status": "completed",
    "output": [{"type": "message", "id": "msg_1", "role": "assistant", "status": "completed",
                "content": [{"type": "output_text", "text": "Hi!", "annotations": []}]}],
    "usage": {"input_tokens": 3, "output_tokens": 2}})
end

describe CrystalLLM::Chat do
  describe "#with_citations" do
    it "enables citations with no arguments" do
      chat = ChatSpec.chat.with_citations

      chat.citations.should be_true
    end

    it "disables citations with with_citations(false)" do
      chat = ChatSpec.chat.with_citations

      chat.with_citations(false)

      chat.citations.should be_false
    end

    it "rejects nil" do
      expect_raises(ArgumentError, /accepts true or false/) { ChatSpec.chat.with_citations(nil) }
    end
  end

  describe "citations" do
    context "with scripted/scripted-1" do
      it "cites text documents in responses" do
        calls = ChatSpec.script(ChatCitationsSpec.cited_answer(**ChatCitationsSpec.document_citation))
        chat = ChatSpec.scripted_chat.with_citations

        response = chat.ask("Who created Ruby and when? Use the document.", with: ChatCitationsSpec::FACTS)

        response.citations.should_not be_empty
        citation = response.citations.first
        citation.cited_text.presence.should_not be_nil
        citation.title.should eq("ruby.txt")
        citation.source_index.should eq(0)
        response.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
        calls.first.citations.should be_true
        calls.first.messages.last.attachments.map(&.filename).should eq(["ruby.txt"])
      end

      it "cites tool results returned as search results" do
        tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "knowledge_base",
          arguments: {"query" => JSON::Any.new("Ruby creator")})
        calls = ChatSpec.script(
          CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [tool_call]),
          ChatCitationsSpec.cited_answer(url: "https://example.com/ruby-facts", title: "Ruby Facts",
            cited_text: "created by Yukihiro Matsumoto", start_index: 0, end_index: 38,
            text: ChatCitationsSpec::CONTENT[0...38]))
        chat = ChatSpec.scripted_chat.with_tools(ChatCitationsSpec::KnowledgeBase)

        response = chat.ask("Who created Ruby? Search the knowledge base first and cite your sources.")

        response.citations.should_not be_empty
        citation = response.citations.first
        citation.url.should eq("https://example.com/ruby-facts")
        citation.title.should eq("Ruby Facts")
        citation.cited_text.presence.should_not be_nil
        response.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
        result = calls.last.messages.find!(&.tool_result?)
        JSON.parse(result.content.not_nil!).to_json.should contain("https://example.com/ruby-facts")
      end

      it "streams citations" do
        citation = CrystalLLM::Citation.new(**ChatCitationsSpec.document_citation)
        reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
          handler = call.on_chunk.not_nil!
          handler.call(CrystalLLM::Chunk.new(role: "assistant", content: ChatCitationsSpec::CONTENT))
          handler.call(CrystalLLM::Chunk.new(role: "assistant", content: nil, citations: [citation]))
          ChatCitationsSpec.cited_answer(**ChatCitationsSpec.document_citation)
        end
        ChatSpec.script(reply)
        chat = ChatSpec.scripted_chat.with_citations

        chunks = [] of CrystalLLM::Chunk
        response = chat.ask("Who created Ruby? Use the document.", with: ChatCitationsSpec::FACTS) do |chunk|
          chunks << chunk
        end

        chunks.any? { |chunk| !chunk.citations.empty? }.should be_true
        response.citations.should_not be_empty
        first = response.citations.first
        first.cited_text.presence.should_not be_nil
        response.content.not_nil![first.start_index.not_nil!...first.end_index.not_nil!].should eq(first.text)
      end
    end

    context "with a model that does not support citations" do
      it "warns when citations are requested" do
        OpenAISpec.with_base([FakeLLM.json(ChatCitationsSpec::RESPONSE)]) do |base|
          CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
          CrystalLLM.config.openai_api_key = "test-key"
          CrystalLLM.config.openai_api_base = "#{base}/v1"
          response = nil
          log = capture_log do
            response = CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai).with_citations.ask("Say hi")
          end

          response.not_nil!.citations.should be_empty
          log.should match(/does not support citations/)
        end
      end
    end
  end
end
