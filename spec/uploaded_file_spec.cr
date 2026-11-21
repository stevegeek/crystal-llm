# ported from spec/ruby_llm/uploaded_file_spec.rb @ ruby_llm 2.2.3

require "./spec_helper"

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
end
