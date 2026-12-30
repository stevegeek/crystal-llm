# ported from spec/ruby_llm/uploaded_file_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/live_cassette"

private PDF = File.join(__DIR__, "fixtures", "sample.pdf")

describe CrystalLLM::UploadedFile do
  it "holds what the provider reports about a file" do
    created = Time.utc(2026, 1, 2)
    file = CrystalLLM::UploadedFile.new(
      id: "file_123", provider: :openai, filename: "batch.jsonl", byte_size: 1234, created_at: created,
      expires_at: created + 1.day, status: "processed", mime_type: "application/jsonl", purpose: "batch",
      uri: "gs://bucket/batch.jsonl", downloadable: true, metadata: json_hash(%({"object": "file"}))
    )

    file.id.should eq("file_123")
    file.provider.should eq("openai")
    file.filename.should eq("batch.jsonl")
    file.byte_size.should eq(1234)
    file.created_at.should eq(created)
    file.expires_at.should eq(created + 1.day)
    file.status.should eq("processed")
    file.mime_type.should eq("application/jsonl")
    file.purpose.should eq("batch")
    file.uri.should eq("gs://bucket/batch.jsonl")
    file.downloadable.should be_true
    file.metadata.should eq(json_hash(%({"object": "file"})))
  end

  it "defaults everything but the id" do
    file = CrystalLLM::UploadedFile.new(id: "file_123")

    file.provider.should be_nil
    file.byte_size.should be_nil
    file.downloadable.should be_nil
    file.metadata.should be_empty
  end

  it "inspects as one line" do
    file = CrystalLLM::UploadedFile.new(id: "file_123", provider: "openai", filename: "batch.jsonl", byte_size: 1234)

    file.inspect.should eq(
      %(#<CrystalLLM::UploadedFile id: "file_123", provider: "openai", filename: "batch.jsonl", byte_size: 1234>)
    )
  end

  describe "#expired?" do
    it "never expires without a reported expiry" do
      CrystalLLM::UploadedFile.new(id: "file_123").expired?.should be_false
    end

    it "expires once the retention window has passed or is about to" do
      CrystalLLM::UploadedFile.new(id: "file_1", expires_at: Time.utc - 1.hour).expired?.should be_true
      CrystalLLM::UploadedFile.new(id: "file_2", expires_at: Time.utc + 30.seconds).expired?.should be_true
      CrystalLLM::UploadedFile.new(id: "file_3", expires_at: Time.utc + 1.hour).expired?.should be_false
    end
  end

  describe "live listing and deletion" do
    {"anthropic" => nil, "gemini" => nil, "openai" => "user_data"}.each do |provider, purpose|
      it "#{provider} lists an uploaded file and deletes it" do
        LiveCassette.with("uploadedfile_live_listing_and_deletion_#{provider}_lists_an_uploaded_file_and_deletes_it",
          provider) do |context|
          text = CrystalLLM::Attachment.new(IO::Memory.new("Ruby is the best."), filename: "ruby.txt")
          file = context.upload(text, provider: provider, purpose: purpose)

          listed = CrystalLLM::UploadedFile.all(provider: provider, context: context).find!(&.id.==(file.id))
          file.delete(context: context)

          listed.provider.should eq(provider)
          listed.byte_size.should eq(17)
          expect_raises(CrystalLLM::Error) do
            CrystalLLM::UploadedFile.find(file.id, provider: provider, context: context)
          end
        end
      end
    end
  end

  describe "live uploads" do
    # Mistral's Files API only accepts JSONL batches, fine-tune data, or OCR
    # documents, so the PDF goes up with purpose "ocr" there.
    {"anthropic" => nil, "gemini" => nil, "meta" => "user_data", "mistral" => "ocr", "moonshot" => nil,
     "openai" => "user_data", "xai" => nil}.each do |provider, purpose|
      it "#{provider} uploads a PDF through the Files API" do
        LiveCassette.with("uploadedfile_live_uploads_#{provider}_uploads_a_pdf_through_the_files_api",
          provider) do |context|
          file = context.upload(PDF, provider: provider, purpose: purpose)

          file.id.should_not be_empty
          file.byte_size.should eq(File.size(PDF))
        end
      end
    end

    {"openai" => {"gpt-5.6-luna", "user_data"}, "meta" => {"muse-spark-1.3", "user_data"},
     "gemini" => {"gemini-2.5-flash", nil}}.each do |provider, (model, purpose)|
      it "#{provider}/#{model} reuses an uploaded file in chat" do
        cassette = "uploadedfile_live_uploads_#{provider}_#{model.gsub('.', '_')}_reuses_an_uploaded_file_in_chat"
        LiveCassette.with(cassette, provider) do |context, requests|
          file = context.upload(PDF, provider: provider, purpose: purpose)
          response = context.chat(model: model, provider: provider)
            .ask("Summarize this document in one sentence.", with: file)

          response.content.to_s.should match(/pdf|document|lorem|sample/i)
          requests.last.body.should contain(file.uri || file.id)
        end
      end
    end

    it "moonshot/kimi-k3 reuses an uploaded file in chat and downloads its text" do
      LiveCassette.with("uploadedfile_live_uploads_moonshot_kimi-k3_reuses_an_uploaded_file_in_chat_and_downloads_its_text",
        "moonshot") do |context|
        file = context.upload(PDF, provider: :moonshot)
        response = context.chat(model: "kimi-k3", provider: :moonshot)
          .ask("Summarize this document in one sentence.", with: file)

        response.content.to_s.should match(/pdf|document|lorem|sample/i)
        context.download(file.id, provider: :moonshot).to_s.should match(/sample pdf/i)
      end
    end

    it "moonshot/kimi-k3 reads an uploaded image by reference" do
      LiveCassette.with("uploadedfile_live_uploads_moonshot_kimi-k3_reads_an_uploaded_image_by_reference",
        "moonshot") do |context|
        file = context.upload(File.join(__DIR__, "fixtures", "ruby.png"), provider: :moonshot)

        context.chat(model: "kimi-k3", provider: :moonshot)
          .ask("What gemstone is in this image? One word.", with: file).content.to_s.should match(/ruby/i)
      end
    end

    it "meta downloads an uploaded file" do
      LiveCassette.with("uploadedfile_live_uploads_meta_downloads_an_uploaded_file", "meta") do |context|
        file = context.upload(PDF, provider: :meta, purpose: "user_data")

        CrystalLLM::UploadedFile.download(file.id, provider: :meta, context: context).to_blob.bytesize
          .should eq(File.size(PDF))
      end
    end
  end

  describe "without a provider" do
    # Requests go to the provider of the default model: OpenAI's, or
    # Anthropic's in a context that sets another one.
    it "uploads, finds, and downloads with the provider of the default model" do
      StubServer.run do |stubs|
        StubServer.configure("openai", stubs.base)
        CrystalLLM.config.default_model = "gpt-5.4"
        upload = stubs.on("POST", "/v1/files", {id: "file_123", bytes: 6, filename: "batch.jsonl"})
        stubs.on("GET", "/v1/files/file_123", {id: "file_123", bytes: 6, filename: "batch.jsonl"})
        stubs.on("GET", "/v1/files/file_123/content", "jsonl\n", content_type: "application/octet-stream")
        batch = CrystalLLM::Attachment.new(IO::Memory.new("jsonl\n"), filename: "batch.jsonl")

        CrystalLLM::UploadedFile.upload(batch, purpose: "batch").provider.should eq("openai")
        CrystalLLM::UploadedFile.find("file_123").filename.should eq("batch.jsonl")
        CrystalLLM::UploadedFile.download("file_123").to_s.should eq("jsonl\n")
        upload.count.should eq(1)
      end
    end

    it "uploads and downloads with the provider of the context's default model" do
      StubServer.run do |stubs|
        StubServer.configure("openai", stubs.base)
        CrystalLLM.config.default_model = "gpt-5.4"
        context = CrystalLLM.context do |config|
          StubServer.configure("anthropic", stubs.base, config)
          config.default_model = "claude-haiku-4-5"
        end
        stubs.on("POST", "/v1/files", {id: "file_123", size_bytes: 8, filename: "document.pdf"})
        stubs.on("GET", "/v1/files/file_123/content", "content\n", content_type: "application/octet-stream")
        document = CrystalLLM::Attachment.new(IO::Memory.new("content\n"), filename: "document.pdf")

        context.upload(document).provider.should eq("anthropic")
        context.download("file_123").to_s.should eq("content\n")
        stubs.requests.all? { |request| request.headers.has_key?("x-api-key") }.should be_true
      end
    end
  end
end
