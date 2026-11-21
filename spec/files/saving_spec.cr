# ported from spec/ruby_llm/files/saving_spec.rb @ ruby_llm 2.2.3

require "../spec_helper"

private class SpecDownload
  include CrystalLLM::Files::Saving

  def to_blob : Bytes
    Bytes[1, 2, 3]
  end
end

describe CrystalLLM::Files::Saving do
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
