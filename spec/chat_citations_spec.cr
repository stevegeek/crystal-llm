# ported from spec/ruby_llm/chat_citations_spec.rb @ ruby_llm 2.3.0
# The live examples run against a local server that answers with the
# responses upstream recorded for them (spec/fixtures/cassettes/chat).
# facts.txt is upstream's fixture. "warns when citations are requested"
# answers with a response written here.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"
require "./support/recorded_chat"
require "./support/vertexai_provider"

module ChatCitationsSpec
  FACTS = "#{__DIR__}/fixtures/facts.txt"
  PDF   = "#{__DIR__}/fixtures/sample.pdf"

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

  class RubyFactSheet < CrystalLLM::Tool
    description "Loads the fact sheet about the Ruby programming language"

    def self.tool_name : String
      "ruby_fact_sheet"
    end

    def execute
      {"Loaded the fact sheet", [CrystalLLM::Attachment.new(FACTS)]}
    end
  end

  # Runs the block with *provider* answered by the responses recorded for
  # the example *example* of the context for *model*.
  def self.recorded(provider : String, model : String, example : String, & : Array(TransportSpec::Request) ->) : Nil
    name = "chat_citations_with_#{provider}_#{model.gsub(/[.:\/]/, "_")}_#{example}"
    RecordedChat.with_provider(provider, name) { |requests| yield requests }
  end

  # The same for Vertex AI, whose OAuth token the local server hands out.
  def self.recorded_vertexai(example : String, & : ->) : Nil
    name = "chat_citations_with_vertexai_gemini-2_5-flash_#{example}"
    replies = RecordedChat.handler(name, except: ["oauth2.googleapis.com"])
    answered = 0
    handler = VertexSpec::Handler.new do |context, _request|
      answered += 1
      replies.call(context, answered)
    end
    VertexSpec.with_base(handler) do |base, _requests|
      config = CrystalLLM.config
      config.vertexai_project_id = "test-project"
      config.vertexai_location = "us-central1"
      config.vertexai_api_base = "#{base}/v1beta1"
      config.vertexai_service_account_key = VertexSpec.service_account_key("#{base}/token")
      config.max_retries = 0
      yield
    end
  end

  # The text a citation's indexes cut out of *content*.
  def self.cited(content : String?, citation : CrystalLLM::Citation) : String
    content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!]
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
    {"anthropic", "bedrock"}.each do |provider|
      context "with #{provider}/claude-haiku-4-5" do
        it "cites text documents in responses" do
          ChatCitationsSpec.recorded(provider, "claude-haiku-4-5", "cites_text_documents_in_responses") do
            chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider).with_citations

            response = chat.ask("Who created Ruby and when? Use the document.", with: ChatCitationsSpec::FACTS)

            response.citations.should_not be_empty
            citation = response.citations.first
            citation.cited_text.presence.should_not be_nil
            citation.title.should eq("facts.txt")
            citation.source_index.should eq(0)
            ChatCitationsSpec.cited(response.content, citation).should eq(citation.text)
          end
        end

        it "cites PDF documents with page numbers" do
          ChatCitationsSpec.recorded(provider, "claude-haiku-4-5", "cites_pdf_documents_with_page_numbers") do
            chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider).with_citations

            response = chat.ask("What does the document say? Use the document.", with: ChatCitationsSpec::PDF)

            response.citations.should_not be_empty
            citation = response.citations.first
            citation.cited_text.presence.should_not be_nil
            citation.start_page.not_nil!.should be >= 1
          end
        end

        it "cites tool results returned as search results" do
          ChatCitationsSpec.recorded(provider, "claude-haiku-4-5", "cites_tool_results_returned_as_search_results") do
            chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider)
              .with_tools(ChatCitationsSpec::KnowledgeBase)

            response = chat.ask("Who created Ruby? Search the knowledge base first and cite your sources.")

            response.citations.should_not be_empty
            citation = response.citations.first
            citation.url.should eq("https://example.com/ruby-facts")
            citation.title.should eq("Ruby Facts")
            citation.cited_text.presence.should_not be_nil
            ChatCitationsSpec.cited(response.content, citation).should eq(citation.text)
          end
        end

        it "cites documents a tool returns" do
          ChatCitationsSpec.recorded(provider, "claude-haiku-4-5", "cites_documents_a_tool_returns") do
            chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider).with_citations

            response = chat.with_tools(ChatCitationsSpec::RubyFactSheet)
              .ask("Who created Ruby and when? Load the fact sheet first.")

            response.citations.should_not be_empty
            citation = response.citations.first
            citation.title.should eq("facts.txt")
            citation.cited_text.presence.should_not be_nil
            ChatCitationsSpec.cited(response.content, citation).should eq(citation.text)
          end
        end

        it "streams citations" do
          ChatCitationsSpec.recorded(provider, "claude-haiku-4-5", "streams_citations") do
            chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider).with_citations
            chunks = [] of CrystalLLM::Chunk

            response = chat.ask("Who created Ruby? Use the document.", with: ChatCitationsSpec::FACTS) do |chunk|
              chunks << chunk
            end

            chunks.any? { |chunk| !chunk.citations.empty? }.should be_true
            response.citations.should_not be_empty
            citation = response.citations.first
            citation.cited_text.presence.should_not be_nil
            ChatCitationsSpec.cited(response.content, citation).should eq(citation.text)
          end
        end
      end
    end

    context "with bedrock/amazon.nova-2-lite-v1:0" do
      it "answers from tool results returned as search results" do
        ChatCitationsSpec.recorded("bedrock", "amazon.nova-2-lite-v1:0",
          "answers_from_tool_results_returned_as_search_results") do
          chat = CrystalLLM.chat(model: "amazon.nova-2-lite-v1:0", provider: :bedrock)
            .with_tools(ChatCitationsSpec::KnowledgeBase)

          response = chat.ask("Who created Ruby? Search the knowledge base first.")

          response.content.to_s.should contain("Matsumoto")
        end
      end
    end

    context "with perplexity/fast" do
      it "returns search result citations" do
        ChatCitationsSpec.recorded("perplexity", "fast", "returns_search_result_citations") do
          response = CrystalLLM.chat(model: "fast", provider: :perplexity).ask("What is the Ruby programming language?")

          response.citations.should_not be_empty
          response.citations.first.url.presence.should_not be_nil
        end
      end

      it "returns search result citations when streaming" do
        ChatCitationsSpec.recorded("perplexity", "fast", "returns_search_result_citations_when_streaming") do
          chunks = [] of CrystalLLM::Chunk
          response = CrystalLLM.chat(model: "fast", provider: :perplexity)
            .ask("What is the Ruby programming language?") { |chunk| chunks << chunk }

          chunks.should_not be_empty
          response.citations.should_not be_empty
          response.citations.first.url.presence.should_not be_nil
        end
      end
    end

    context "with gemini/gemini-2.5-flash" do
      it "returns grounding citations when search is enabled" do
        ChatCitationsSpec.recorded("gemini", "gemini-2.5-flash", "returns_grounding_citations_when_search_is_enabled") do
          response = CrystalLLM.chat(model: "gemini-2.5-flash", provider: :gemini)
            .with_provider_options(tools: [{google_search: {} of String => String}])
            .ask("What is the latest stable version of Ruby?")

          response.citations.should_not be_empty
          response.citations.first.url.presence.should_not be_nil
          response.tokens.server_tool_use.not_nil!["web_search_requests"].should be > 0
        end
      end
    end

    context "with vertexai/gemini-2.5-flash" do
      it "returns grounding citations when search is enabled" do
        ChatCitationsSpec.recorded_vertexai("returns_grounding_citations_when_search_is_enabled") do
          response = CrystalLLM.chat(model: "gemini-2.5-flash", provider: :vertexai)
            .with_provider_options(tools: [{google_search: {} of String => String}])
            .ask("What is the latest stable version of Ruby?")

          response.citations.should_not be_empty
          response.citations.first.url.presence.should_not be_nil
          response.tokens.server_tool_use.not_nil!["web_search_requests"].should be > 0
        end
      end
    end

    context "with openrouter/perplexity/sonar" do
      it "returns search result citations" do
        ChatCitationsSpec.recorded("openrouter", "perplexity/sonar", "returns_search_result_citations") do
          response = CrystalLLM.chat(model: "perplexity/sonar", provider: :openrouter, assume_model_exists: true)
            .ask("What is the Ruby programming language?")

          response.citations.should_not be_empty
          response.citations.first.url.presence.should_not be_nil
        end
      end
    end

    context "with cohere/command-a-plus-05-2026" do
      it "cites text documents in responses" do
        ChatCitationsSpec.recorded("cohere", "command-a-plus-05-2026", "cites_text_documents_in_responses") do
          chat = CrystalLLM.chat(model: "command-a-plus-05-2026", provider: :cohere).with_citations

          response = chat.ask("Who created Ruby and when? Use the document.", with: ChatCitationsSpec::FACTS)

          response.citations.should_not be_empty
          citation = response.citations.first
          citation.cited_text.presence.should_not be_nil
          citation.title.should eq("facts.txt")
          citation.source_index.should eq(0)
          ChatCitationsSpec.cited(response.content, citation).should eq(citation.text)
        end
      end

      it "cites tool results returned as search results" do
        ChatCitationsSpec.recorded("cohere", "command-a-plus-05-2026", "cites_tool_results_returned_as_search_results") do
          response = CrystalLLM.chat(model: "command-a-plus-05-2026", provider: :cohere)
            .with_tools(ChatCitationsSpec::KnowledgeBase)
            .ask("Who created Ruby? Search the knowledge base first and cite your sources.")

          response.citations.should_not be_empty
          response.citations.first.cited_text.presence.should_not be_nil
        end
      end

      it "streams citations" do
        ChatCitationsSpec.recorded("cohere", "command-a-plus-05-2026", "streams_citations") do
          chat = CrystalLLM.chat(model: "command-a-plus-05-2026", provider: :cohere).with_citations
          chunks = [] of CrystalLLM::Chunk

          response = chat.ask("Who created Ruby? Use the document.", with: ChatCitationsSpec::FACTS) { |chunk| chunks << chunk }

          chunks.flat_map(&.citations).should_not be_empty
          citation = response.citations.first
          ChatCitationsSpec.cited(response.content, citation).should eq(citation.text)
        end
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

    context "with openai/gpt-5-search-api" do
      it "returns url citations when web search is enabled" do
        ChatCitationsSpec.recorded("openai", "gpt-5-search-api", "returns_url_citations_when_web_search_is_enabled") do
          response = CrystalLLM.chat(model: "gpt-5-search-api", provider: :openai)
            .with_provider_options(web_search_options: {} of String => String)
            .ask("What is the latest stable version of Ruby? Cite your sources.")

          response.citations.should_not be_empty
          citation = response.citations.first
          citation.url.presence.should_not be_nil
          ChatCitationsSpec.cited(response.content, citation).should eq(citation.text) if citation.text
        end
      end
    end
  end
end
