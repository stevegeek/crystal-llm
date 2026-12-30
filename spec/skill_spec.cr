# ported from spec/ruby_llm/skill_spec.rb @ ruby_llm 2.3.0.
# Skill folders are written to a temporary directory removed after each
# example, and `Skill.roots` is reset after each. "reads a skill under a
# path the locale left without an encoding" reads a path with a non-ASCII
# folder name: Crystal Strings have no encoding to lose.
# Not ported:
# - "starts with app/skills under Rails.root in Rails" (Rails).

require "./spec_helper"
require "file_utils"

module SkillSpec
  FIXTURES = File.expand_path("fixtures/skills", __DIR__)

  class_property tmpdir = ""

  def self.write_skill(name : String, front_matter : String, body : String = "Do the thing.\n",
                       root : String = tmpdir) : String
    folder = File.join(root, name)
    Dir.mkdir_p(folder)
    File.write(File.join(folder, "SKILL.md"), "---\n#{front_matter}---\n#{body}")
    folder
  end
end

describe CrystalLLM::Skill do
  before_each do
    SkillSpec.tmpdir = File.join(Dir.tempdir, "crystal_llm-skills-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(SkillSpec.tmpdir)
  end

  after_each do
    CrystalLLM::Skill.roots = nil
    FileUtils.rm_rf(SkillSpec.tmpdir)
  end

  it "reports a SKILL.md that is not UTF-8 as an invalid skill" do
    File.write(File.join(SkillSpec.tmpdir, "SKILL.md"),
      "---\nname: broken\ndescription: \xFF\n---\nBody\n")

    expect_raises(CrystalLLM::InvalidSkillError, /valid UTF-8/) { CrystalLLM::Skill.new(SkillSpec.tmpdir) }
  end

  describe ".new" do
    it "reads a skill under a path the locale left without an encoding" do
      folder = SkillSpec.write_skill("pdf-forms", "name: pdf-forms\ndescription: Fills PDF forms.\n",
        root: File.join(SkillSpec.tmpdir, "café"))

      CrystalLLM::Skill.new(String.new(folder.to_slice)).name.should eq("pdf-forms")
    end

    it "reads the front matter and the instructions" do
      skill = CrystalLLM::Skill.new(File.join(SkillSpec::FIXTURES, "ticket-codes"))

      skill.name.should eq("ticket-codes")
      skill.description.should start_with("Builds the official code for a support ticket number.")
      skill.license.should eq("MIT")
      skill.metadata.should eq({"author" => "ruby_llm", "version" => "1.0"})
      skill.compatibility.should be_nil
      skill.allowed_tools.should eq([] of String)
      skill.path.should eq(File.join(SkillSpec::FIXTURES, "ticket-codes"))
      skill.instructions.should start_with("\n# Ticket codes")
      skill.inspect.should start_with(%(#<CrystalLLM::Skill name: "ticket-codes", description: ))
    end

    it "reads the optional fields and ignores keys the specification does not define" do
      folder = SkillSpec.write_skill("pdf-tools", <<-YAML + "\n")
        name: pdf-tools
        description: Fills PDF forms.
        compatibility: Requires poppler
        allowed-tools: Bash(pdftotext:*) Read
        metadata:
          version: 2
        x-vendor-flag: true
        YAML

      skill = CrystalLLM::Skill.new(folder)

      skill.compatibility.should eq("Requires poppler")
      skill.allowed_tools.should eq(%w[Bash(pdftotext:*) Read])
      skill.metadata.should eq({"version" => "2"})
    end

    it "accepts a Pathname, a relative path, and a byte order mark" do
      folder = File.join(SkillSpec.tmpdir, "notes")
      Dir.mkdir_p(folder)
      File.write(File.join(folder, "SKILL.md"), "\u{FEFF}---\nname: notes\ndescription: Takes notes.\n---\nBody\n")

      CrystalLLM::Skill.new(Path.new(folder)).name.should eq("notes")
      previous = Dir.current
      begin
        Dir.cd(SkillSpec.tmpdir)
        CrystalLLM::Skill.new("notes").path.should eq(File.realpath(folder))
      ensure
        Dir.cd(previous)
      end
    end

    it "raises SkillNotFoundError without a folder or a SKILL.md" do
      Dir.mkdir_p(File.join(SkillSpec.tmpdir, "empty"))

      expect_raises(CrystalLLM::SkillNotFoundError, /missing/) do
        CrystalLLM::Skill.new(File.join(SkillSpec.tmpdir, "missing"))
      end
      expect_raises(CrystalLLM::SkillNotFoundError, /SKILL\.md/) do
        CrystalLLM::Skill.new(File.join(SkillSpec.tmpdir, "empty"))
      end
    end

    {
      "no front matter"                    => {nil, /must start with YAML front matter/},
      "front matter that is not a mapping" => {"- a\n- b\n", /must be a YAML mapping/},
      "invalid YAML"                       => {"name: [unclosed\n", /not valid YAML/},
      "no name"                            => {"description: Does things.\n", /needs a name/},
      "no description"                     => {"name: broken\n", /needs a description/},
      "a blank description"                => {"name: broken\ndescription: '  '\n", /needs a description/},
      "a description that is not a string" => {"name: broken\ndescription: [a]\n", /description must be a string/},
      "an uppercase name"                  => {"name: Broken\ndescription: Does things.\n", /lowercase letters/},
      "a leading hyphen"                   => {"name: -broken\ndescription: Does things.\n", /lowercase letters/},
      "consecutive hyphens"                => {"name: bro--ken\ndescription: Does things.\n", /lowercase letters/},
      "a name that is not the folder name" => {"name: other\ndescription: Does things.\n", /match its folder name/},
      "a description over 1024 characters" => {"name: broken\ndescription: #{"a" * 1025}\n", /at most 1024/},
      "compatibility over 500 characters"  => {"name: broken\ndescription: Does things.\ncompatibility: #{"a" * 501}\n",
                                              /at most 500/},
      "metadata that is not a mapping" => {"name: broken\ndescription: Does things.\nmetadata: x\n", /metadata/},
    }.each do |problem, (front_matter, message)|
      it "raises InvalidSkillError for #{problem}" do
        folder = File.join(SkillSpec.tmpdir, "broken")
        Dir.mkdir_p(folder)
        File.write(File.join(folder, "SKILL.md"), front_matter ? "---\n#{front_matter}---\nBody\n" : "# Just Markdown\n")

        error = expect_raises(CrystalLLM::InvalidSkillError, %r{broken/SKILL\.md .*}) do
          CrystalLLM::Skill.new(folder)
        end
        error.message.to_s.should match(message)
      end
    end

    it "accepts a 64-character name and rejects a 65-character one" do
      ok = SkillSpec.write_skill("a" * 64, "name: #{"a" * 64}\ndescription: Long.\n")
      long = SkillSpec.write_skill("a" * 65, "name: #{"a" * 65}\ndescription: Long.\n")

      CrystalLLM::Skill.new(ok).name.size.should eq(64)
      expect_raises(CrystalLLM::InvalidSkillError, /at most 64/) { CrystalLLM::Skill.new(long) }
    end
  end

  describe ".roots" do
    it "starts with app/skills under the working directory" do
      CrystalLLM::Skill.roots.to_a.should eq([File.join(Dir.current, "app/skills")])
    end

    it "finds skills in appended roots, with earlier roots first" do
      engine = File.join(SkillSpec.tmpdir, "engine")
      SkillSpec.write_skill("ticket-codes", "name: ticket-codes\ndescription: The engine's copy.\n", root: engine)
      SkillSpec.write_skill("engine-only", "name: engine-only\ndescription: Ships with the engine.\n", root: engine)
      CrystalLLM::Skill.roots << SkillSpec::FIXTURES << engine

      CrystalLLM::Skill.find(:ticket_codes).path.to_s.should eq(File.join(SkillSpec::FIXTURES, "ticket-codes"))
      CrystalLLM::Skill.find("engine-only").description.should eq("Ships with the engine.")
      CrystalLLM::Skill.all.map(&.name).should eq(%w[csv-report ticket-codes engine-only])
    end
  end

  describe ".find" do
    before_each { CrystalLLM::Skill.roots << SkillSpec::FIXTURES }

    it "raises SkillNotFoundError for a missing skill or a name that is not a folder name" do
      expect_raises(CrystalLLM::SkillNotFoundError, /No skill named missing/) { CrystalLLM::Skill.find(:missing) }
      expect_raises(CrystalLLM::SkillNotFoundError) { CrystalLLM::Skill.find("../skills/ticket-codes") }
    end
  end

  describe ".all" do
    it "returns nothing when no root exists" do
      CrystalLLM::Skill.all.should eq([] of CrystalLLM::Skill)
    end

    it "skips folders without a SKILL.md and raises for an invalid skill" do
      Dir.mkdir_p(File.join(SkillSpec.tmpdir, "not-a-skill"))
      SkillSpec.write_skill("broken", "name: other\ndescription: Wrong name.\n")
      CrystalLLM::Skill.roots << SkillSpec.tmpdir

      expect_raises(CrystalLLM::InvalidSkillError, /match its folder name/) { CrystalLLM::Skill.all }
    end
  end

  describe "#resolve_file" do
    it "returns files inside the skill folder" do
      skill = CrystalLLM::Skill.new(File.join(SkillSpec::FIXTURES, "ticket-codes"))

      skill.resolve_file("references/FORMAT.md")
        .should eq(File.join(SkillSpec::FIXTURES, "ticket-codes/references/FORMAT.md"))
      skill.resolve_file("./references//FORMAT.md").should end_with("references/FORMAT.md")
    end

    it "refuses paths that leave the folder" do
      skill = CrystalLLM::Skill.new(File.join(SkillSpec::FIXTURES, "ticket-codes"))

      ["../csv-report/SKILL.md", "/etc/passwd", "references/../../csv-report/SKILL.md", "C:/Windows"].each do |path|
        expect_raises(ArgumentError, /not a path inside the ticket-codes skill/) { skill.resolve_file(path) }
      end
    end

    it "refuses symbolic links that point outside the folder" do
      folder = SkillSpec.write_skill("linked", "name: linked\ndescription: Links out.\n")
      File.write(File.join(SkillSpec.tmpdir, "secret.txt"), "secret")
      File.symlink(File.join(SkillSpec.tmpdir, "secret.txt"), File.join(folder, "secret.txt"))
      File.symlink(File.join(folder, "SKILL.md"), File.join(folder, "inside.md"))
      linked = CrystalLLM::Skill.new(folder)

      expect_raises(ArgumentError, /not a path inside/) { linked.resolve_file("secret.txt") }
      linked.resolve_file("inside.md").should eq(File.join(File.realpath(folder), "SKILL.md"))
    end
  end
end
