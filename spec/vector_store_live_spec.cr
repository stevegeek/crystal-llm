# ported from spec/ruby_llm/vector_store_live_spec.rb @ ruby_llm 2.3.0
#
# Replays the cassettes against a local server.
require "./spec_helper"
require "./support/live_cassette"

private NAME = "RubyLLM vector store integration test"

private def facts : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(
    IO::Memory.new("The fictional test project is codenamed saffron and has seven paper robots."),
    filename: "facts.txt")
end

# Gemini's file search imports, polled without waiting.
class CrystalLLM::Protocols::Gemini::FileSearchStores
  private def operation_poll_interval : Time::Span
    Time::Span.zero
  end
end

describe CrystalLLM::VectorStore do
  {
    "openai"  => {"gpt-5.6-luna", nil},
    "azure"   => {"gpt-5.6-luna", :responses},
    "gemini"  => {"gemini-3.5-flash", nil},
    "mistral" => {"mistral-small-latest", :conversations},
  }.each do |provider, (model, protocol)|
    context "with #{provider}" do
      it "indexes a document and searches it through the file search tool" do
        cassette = "vectorstore_with_#{provider}_indexes_a_document_and_searches_it_through_the_file_search_tool"
        LiveCassette.with(cassette, provider) do |context, requests|
          store = CrystalLLM::VectorStore.create(NAME, provider: provider, context: context)
          document = store.add(facts, attributes: {project: "saffron"})
          document.attributes.not_nil!["project"].should eq("saffron") unless provider == "azure"

          store.wait(timeout: 300, interval: 0).should be(store)
          store.documents.map { |entry| {entry.id, entry.status} }.should eq([{document.id, "ready"}])
          CrystalLLM::VectorStore.find(store.id, provider: provider, context: context).name.should eq(NAME)

          response = context.chat(model: model, provider: provider, protocol: protocol)
            .with_provider_tools(file_search: store)
            .ask("Search the documents. What is the fictional project codename and how many paper robots does it have?")
          response.content.to_s.should match(/saffron/i)
          response.content.to_s.should match(/seven|7/i)

          store.remove(document).should be(store)
          store.delete
          requests.last.method.should eq("DELETE")
        end
      end
    end
  end
end
