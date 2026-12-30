# ported from the Mistral examples of spec/ruby_llm/provider_spec.rb,
# provider_api_base_spec.rb, provider_account_identity_spec.rb and
# protocol_supported_attachment_spec.rb @ ruby_llm 2.2.3.

require "../spec_helper"
require "../support/mistral_provider"

private def request(operation : String? = nil) : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: operation)
end

private def attachment(name : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("bytes"), filename: name)
end

describe CrystalLLM::Providers::Mistral do
  describe "registration" do
    it "registers its protocols, chat completions first" do
      CrystalLLM::Providers::Mistral.protocols.keys.should eq(%w[chat_completions conversations files vector_stores voices])
      CrystalLLM::Providers::Mistral.default_protocol.should eq("chat_completions")
      (CrystalLLM::Providers::Mistral.protocols["chat_completions"] <= CrystalLLM::Providers::Mistral::ChatCompletions)
        .should be_true
    end

    it "registers as mistral" do
      CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)

      CrystalLLM::Provider.resolve(:mistral).should eq(CrystalLLM::Providers::Mistral)
      CrystalLLM::Providers::Mistral.slug.should eq("mistral")
      CrystalLLM::Providers::Mistral.display_name.should eq("Mistral")
    end

    it "declares its configuration" do
      CrystalLLM::Providers::Mistral.configuration_options.should eq(%w[mistral_api_key mistral_api_base])
      CrystalLLM::Providers::Mistral.configuration_requirements.should eq(%w[mistral_api_key])
      CrystalLLM::Providers::Mistral.configured?(CrystalLLM::Configuration.new).should be_false
      CrystalLLM::Providers::Mistral.configured?(MistralSpec.config).should be_true
      CrystalLLM::Providers::Mistral.models_dev_provider_ids.should eq(%w[mistral])
      CrystalLLM::Providers::Mistral.open_telemetry_name.should eq("mistral_ai")
    end

    it "refuses to start without a key" do
      expect_raises(CrystalLLM::ConfigurationError, /mistral_api_key/) do
        CrystalLLM::Providers::Mistral.new(CrystalLLM::Configuration.new)
      end
    end
  end

  describe "#api_base" do
    it "defaults to Mistral's API" do
      MistralSpec.provider.api_base.should eq("https://api.mistral.ai/v1")
    end

    it "takes a configured base" do
      MistralSpec.provider(MistralSpec.config("https://mistral-proxy.example.com/v1")).api_base
        .should eq("https://mistral-proxy.example.com/v1")
    end

    it "rejects a base that ends in an endpoint path" do
      expect_raises(CrystalLLM::ConfigurationError, /mistral_api_base should look like .*without \/chat\/completions/) do
        MistralSpec.provider(MistralSpec.config("https://api.mistral.ai/v1/chat/completions"))
      end
    end
  end

  describe "#headers" do
    it "authenticates with a bearer token" do
      MistralSpec.provider.headers.should eq({"Authorization" => "Bearer test-key"})
    end
  end

  it "has no account identity" do
    MistralSpec.provider.account_identity.should be_nil
  end

  it "bills batches at half price" do
    MistralSpec.provider.batch_cost_multiplier(model: MistralSpec.model, component: CrystalLLM::Cost::Component::Input)
      .should eq(0.5)
  end

  describe "#protocol_for" do
    it "speaks Chat Completions, and Conversations to paint" do
      provider = MistralSpec.provider

      (provider.protocol_for(MistralSpec.model, request) <= CrystalLLM::Providers::Mistral::ChatCompletions)
        .should be_true
      (provider.protocol_for(MistralSpec.model, request("embed")) <= CrystalLLM::Providers::Mistral::ChatCompletions)
        .should be_true
      provider.protocol_for(MistralSpec.model, request("paint"))
        .should eq(CrystalLLM::Providers::Mistral::Conversations)
    end

    it "takes the protocol the configuration names" do
      config = MistralSpec.config
      config.mistral_protocol = "conversations"

      MistralSpec.provider(config).protocol_for(MistralSpec.model, request)
        .should eq(CrystalLLM::Providers::Mistral::Conversations)
    end
  end

  describe "attachments" do
    it "takes images, audio, PDFs, documents, and text on both chat protocols" do
      [MistralSpec.chat_completions, MistralSpec.conversations].each do |protocol|
        %w[a.png a.wav a.pdf a.docx a.pptx a.txt].each do |name|
          protocol.supported_attachment?(attachment(name)).should be_true
        end
        protocol.supported_attachment?(attachment("a.mp4")).should be_false
      end
    end

    it "renders each kind in Mistral's dialect" do
      parts = MistralSpec.chat_completions.render_content("Look",
        [attachment("a.png"), attachment("a.pdf"), attachment("a.wav"), attachment("a.txt")]).as(Array(JSON::Any))

      parts.map(&.["type"].as_s).should eq(%w[text image_url document_url input_audio text])
      parts[1]["image_url"].as_s.should start_with("data:image/png;base64,")
      parts[2]["document_url"].as_s.should start_with("data:application/pdf;base64,")
      MistralSpec.chat_completions.render_content("Look").should eq("Look")
    end

    it "refuses a video" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        MistralSpec.conversations.render_content("Look", [attachment("a.mp4")])
      end
    end

    # The Mistral example of protocols/chat_completions/request_shapes_spec.rb,
    # which ruby_llm builds through a Chat.
    it "describes the documents Mistral renders" do
      pdf = CrystalLLM::Attachment.new(Path[__DIR__].parent / "fixtures" / "sample.pdf")
      protocol = MistralSpec.chat_completions
      payload = protocol.render_payload([MistralSpec.user("secret", attachments: [pdf])], tools: MistralSpec.tools,
        temperature: nil, model: MistralSpec.model)

      protocol.request_shape(payload).not_nil!.turns.map(&.to_s)
        .should eq(["#0 user: text (6 chars), application/pdf (18810 bytes)"])
    end
  end
end
