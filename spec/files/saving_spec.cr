# ported from spec/ruby_llm/files/saving_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"

private class SpecDownload
  include CrystalLLM::Files::Saving

  def to_blob : Bytes
    Bytes[1, 2, 3]
  end
end

private BYTES = Bytes[0xFF, 0x62, 0x79, 0x74, 0x65, 0x73]

describe CrystalLLM::Files::Saving do
  {
    "DownloadedFile" => ->(path : String) { CrystalLLM::DownloadedFile.new(BYTES).save(path) },
    "Image"          => ->(path : String) { CrystalLLM::Image.new(data: Base64.strict_encode(BYTES), mime_type: "image/png").save(path) },
    "Speech"         => ->(path : String) { CrystalLLM::Speech.new(data: String.new(BYTES), model: "tts").save(path) },
    "Video"          => ->(path : String) { CrystalLLM::Video.new(data: String.new(BYTES)).save(path) },
    "MCP::Resource"  => ->(path : String) do
      CrystalLLM::MCP::Resource.new(CrystalLLM.mcp(url: "http://127.0.0.1:9/mcp", name: "files"), json_hash({uri: "file:///a", blob: Base64.strict_encode(BYTES)}.to_json)).save(path)
    end,
  }.each do |name, save|
    it "writes the bytes of a #{name} and returns the path as given" do
      path = File.tempname("crystal_llm_saving", ".bin")
      begin
        save.call(path).should eq(path)
        File.open(path, &.getb_to_end).should eq(BYTES)
      ensure
        File.delete?(path)
      end
    end
  end

  it "expands the path before writing" do
    home = ENV["HOME"]?
    directory = File.tempname("crystal_llm_home")
    Dir.mkdir(directory)
    ENV["HOME"] = directory

    CrystalLLM::DownloadedFile.new("bytes").save("~/result.bin").should eq("~/result.bin")

    File.read(File.join(directory, "result.bin")).should eq("bytes")
  ensure
    ENV["HOME"] = home
    directory.try { |path| FileUtils.rm_rf(path) }
  end

  it "writes the blob to the path and returns the path" do
    path = File.tempname("crystal_llm_saving", ".bin")
    begin
      SpecDownload.new.save(path).should eq(path)
      File.open(path, &.getb_to_end).should eq(Bytes[1, 2, 3])
    ensure
      File.delete?(path)
    end
  end
end
