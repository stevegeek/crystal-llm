# ported from spec/ruby_llm/stored_file_spec.rb @ ruby_llm 2.2.3.

require "./spec_helper"

private class SpecFileOwner
  include CrystalLLM::Accounting::Usage::Owner
end

private def file(byte_size : Int = 10, **attributes) : CrystalLLM::StoredFile
  CrystalLLM::StoredFile.new(**attributes, path: "reports/q3.pdf", byte_size: byte_size,
    content_type: "application/pdf", digest: "abc")
end

describe CrystalLLM::StoredFile do
  it "reads its file name and whether it is text" do
    file.filename.should eq("q3.pdf")
    file.text?.should be_false
    CrystalLLM::StoredFile.new(path: "a.csv", byte_size: 1, content_type: "text/csv").text?.should be_true
  end

  it "gives its size for people to read" do
    sizes = [0_i64, 1_i64, 512_i64, 1536_i64, 5_i64 * (1024_i64**2), 3_i64 * (1024_i64**3), 2_i64 * (1024_i64**4),
             1024_i64**6]

    sizes.map { |byte_size| file(byte_size: byte_size).human_size }
      .should eq(["0 bytes", "1 byte", "512 bytes", "1.5 KB", "5.0 MB", "3.0 GB", "2.0 TB", "1048576.0 TB"])
  end

  it "equals a file with the same path, size, type, and digest, whenever and by whomever it was written" do
    same = file(updated_at: Time.utc, owner: "someone")

    file.should eq(same)
    file.hash.should eq(same.hash)
    file.should_not eq(file(byte_size: 11))
    (file == file.to_h).should be_false
    file.eql?(same).should be_true
    file.eql?(file(byte_size: 11)).should be_false
    file.eql?(file.to_h).should be_false
  end

  it "hands back who wrote it and when" do
    owner = SpecFileOwner.new
    written = Time.utc(2026, 1, 2)
    stored = file(updated_at: written, owner: owner)

    stored.owner.should be(owner)
    stored.updated_at.should eq(written)
    stored.digest.should eq("abc")
  end

  it "turns into a NamedTuple that builds it again, and inspects in one line" do
    file.to_h.should eq({path: "reports/q3.pdf", byte_size: 10_i64, content_type: "application/pdf", digest: "abc",
                         updated_at: nil, owner: nil})
    CrystalLLM::StoredFile.new(**file.to_h).should eq(file)
    file.inspect.should eq(
      %(#<CrystalLLM::StoredFile path: "reports/q3.pdf", byte_size: 10, content_type: "application/pdf">)
    )
  end
end
