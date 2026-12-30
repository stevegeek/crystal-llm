# ported from spec/ruby_llm/mcp/skill_spec.rb @ ruby_llm 2.3.0
#
# Entries, files, and digests are the examples of the Skills extension
# specification (io.modelcontextprotocol/skills, revision 2026-07-28).
# ruby_llm chats on OpenAI; nothing here asks a model, so the chats run on
# the scripted provider, and what `mounted_skills` holds is read from a run.
require "../spec_helper"
require "../support/chat_helpers"
require "../support/code_execution_helpers"
require "../support/mcp_helpers"
require "digest/sha256"
require "file_utils"

class CrystalLLM::Chat
  def spec_add_tool_result(tool_call : ToolCall, result : ToolResult) : Message
    add_tool_result_message(tool_call, result)
  end
end

module MCPSkillSpec
  alias Entry = Hash(String, JSON::Any)
  alias Loader = CrystalLLM::Skill::Loader

  PDF    = "skill://pdf-processing/SKILL.md"
  DAILY  = "skill://reports/daily/SKILL.md"
  HEADER = "# Skill: pdf-processing\n\nThis skill comes from the docs MCP server"
  CUT    = "characters shown. Ask for a narrower query or the next page.]"
  SKILLS = %({"resources": {}, "extensions": {"io.modelcontextprotocol/skills": {"directoryRead": true}}})
  BODY   = "\n# PDF processing\n\nChoose the matching template from `templates/`.\n"
  FILES  = {
    PDF                                                  => "---\nname: pdf-processing\ndescription: Extract, fill, and assemble PDF documents\n---\n#{BODY}",
    "skill://pdf-processing/templates/invoice.md"        => "# Invoice\n\nCustomer:\nAmount:\n",
    "skill://pdf-processing/templates/purchase-order.md" => "# Purchase order\n\nSupplier:\nItems:\n",
    "skill://pdf-processing/templates/credit-note.md"    => "# Credit note\n\nInvoice:\nCredit amount:\n",
  }
  DAILY_FILES = {
    DAILY => "---\nname: daily\ndescription: Assemble today's operational report from live data\n---\n" \
             "Read data/today.md.\n",
    "skill://reports/daily/data/today.md" => "Orders: 12\n",
  }
  PAGES = <<-JSON
    [[{"uri": "skill://acme/billing/refunds/SKILL.md",
       "frontmatter": {"name": "refunds", "description": "Process customer refund requests per company policy",
                       "license": "Apache-2.0"},
       "resources": [
         {"uri": "skill://acme/billing/refunds/SKILL.md",
          "digest": "sha256:ae7bc7e45f44a6381977ef1f772cbad6e38d8ec78903ea7b87abb373815a8f89", "size": 175},
         {"uri": "skill://acme/billing/refunds/examples/email.md",
          "digest": "sha256:a724fa5ed3b9e39c0e731fe1f0e866eb46d23969af25ecf0d5f41982e3e36bea", "size": 58}]},
      {"uri": "skill://reports/daily/SKILL.md",
       "frontmatter": {"name": "daily", "description": "Assemble today's operational report from live data"},
       "resources": "dynamic"}],
     [{"uri": "skill://pdf-processing/SKILL.md",
       "frontmatter": {"name": "pdf-processing", "description": "Extract, fill, and assemble PDF documents"},
       "resources": [
         {"uri": "skill://pdf-processing/SKILL.md",
          "digest": "sha256:99b737495721155ece826d57521e2d66141ebdc1344a400487481ea2642ab19e", "size": 151},
         {"uri": "skill://pdf-processing/templates/invoice.md",
          "digest": "sha256:61f4ea6d2c75fde1b4977219e7e3107d491c3c26aefb6686e84d6281c088d9ee", "size": 29},
         {"uri": "skill://pdf-processing/templates/purchase-order.md",
          "digest": "sha256:f2ff774b1737ff3dec81c47946f9976f18a1a9f69dda0a81f22eabd95173c158", "size": 35}]}]]
    JSON

  class Declared < CrystalLLM::MCP
    extension :skills
  end

  # A server of skills, whose pages and files an example may change.
  class Docs
    getter pages : Array(Array(Entry))
    getter files : Hash(String, String)

    # Where a file says it was read from, when that is not where it was.
    getter served_at = {} of String => String

    # The URI an entry is the answer for, when it is not its own.
    getter answered_for = {} of String => String
    getter server : MCPStreams::Server { serve }
    getter mcp : CrystalLLM::MCP { CrystalLLM.mcp(url: server.url, name: "docs") }
    getter sandbox = FakeSandbox.new
    getter chat : CrystalLLM::Chat { CodeExecutionSpec.chat(sandbox) }

    def initialize(@capabilities : String = SKILLS)
      @pages = JSON.parse(PAGES).as_a.map(&.as_a.map(&.as_h))
      @files = FILES.dup
    end

    def refunds : Entry
      pages[0][0]
    end

    def pdf : Entry
      pages[1][0]
    end

    def set(entry : Entry, name : String, value) : Nil
      entry[name] = JSON.parse(value.to_json)
    end

    def resources(entry : Entry = pdf) : Array(JSON::Any)
      entry["resources"].as_a
    end

    # Serves *content* at *uri*, and lists it with the PDF skill.
    def list(uri : String, content : String) : Nil
      files[uri] = content
      resources << MCPSkillSpec.listed(uri, content)
    end

    def skill(name : String = "pdf-processing") : CrystalLLM::MCP::Skill
      mcp.skills.find! { |skill| skill.name == name }
    end

    def load(file : String? = nil, *, skill : String = "pdf-processing") : CrystalLLM::ToolResult
      tool = chat.tools["load_skill"]
      file ? tool.call(skill: skill, file: file) : tool.call(skill: skill)
    end

    # What `load` returns for a file or skill it cannot read.
    def error(file : String? = nil) : String
      load(file).as(JSON::Any)["error"].as_s
    end

    # Adds a call of load_skill to the chat, and returns it.
    def call_load(skill : String = "pdf-processing", file : String? = nil) : CrystalLLM::ToolCall
      arguments = {"skill" => skill}
      arguments["file"] = file if file
      message = MCPSkillSpec.calling("load_skill", arguments)
      chat.add_message(message)
      message.tool_calls.first
    end

    # Has the model load a skill, or a file of one, as a run would.
    def model_loads(skill : String = "pdf-processing", file : String? = nil) : Nil
      call = call_load(skill, file)
      chat.add_message(role: :tool, content: load(file, skill: skill).as(String), tool_call_id: call.id)
    end

    def waits_for_approval? : Bool
      chat.tools["run_code"].requires_approval?(MCPSkillSpec.calling("run_code", {"code" => "echo hi"}).tool_calls.first)
    end

    def reads : Array(String)
      server.requests_for("resources/read").map { |request| request.body.not_nil!["params"]["uri"].as_s }
    end

    def close : Nil
      @mcp.try(&.close)
      @server.try(&.close)
    end

    private def serve : MCPStreams::Server
      MCPStreams::Server.new do |request, reply|
        params = request.body.not_nil!["params"]? || JSON::Any.new(Entry.new)
        case request.rpc_method
        when "server/discover"
          reply.json({result: {supportedVersions: ["2026-07-28"], capabilities: JSON.parse(@capabilities)}})
        when "skills/list"    then list_page(reply, params["cursor"]?.try(&.as_s.to_i) || 0)
        when "skills/get"     then get(reply, params["uri"].as_s)
        when "resources/read" then read(reply, params["uri"].as_s)
        end
      end
    end

    private def complete(reply : MCPStreams::Reply, fields) : Nil
      result = {"resultType" => "complete", "ttlMs" => 300_000, "cacheScope" => "public"}
      reply.json({"result" => JSON.parse(result.to_json).as_h.merge(JSON.parse(fields.to_json).as_h)})
    end

    private def list_page(reply : MCPStreams::Reply, page : Int32) : Nil
      return complete(reply, {skills: pages[page]}) unless page < pages.size - 1

      complete(reply, {skills: pages[page], nextCursor: (page + 1).to_s})
    end

    private def get(reply : MCPStreams::Reply, uri : String) : Nil
      entry = pages.flatten.find { |candidate| candidate["uri"] == uri || answered_for[candidate["uri"].as_s]? == uri }
      return complete(reply, {skill: entry}) if entry

      reply.json({error: {code: -32_602, message: "No skill is served at #{uri}"}})
    end

    private def read(reply : MCPStreams::Reply, uri : String) : Nil
      text = files[uri]? || return reply.json({error: {code: -32_602, message: "Unknown resource #{uri}"}})
      body = text.valid_encoding? ? {"text" => text} : {"blob" => Base64.strict_encode(text)}
      content = {"uri" => served_at.fetch(uri, uri), "mimeType" => "text/markdown"}.merge(body)
      complete(reply, {contents: [content]})
    end
  end

  def self.docs(capabilities : String = SKILLS, & : Docs ->) : Nil
    docs = Docs.new(capabilities)
    begin
      yield docs
    ensure
      docs.close
    end
  end

  # A server whose dynamic skill has files.
  def self.daily(& : Docs, CrystalLLM::MCP::Skill ->) : Nil
    docs do |docs|
      docs.files.merge!(DAILY_FILES)
      yield docs, docs.skill("daily")
    end
  end

  # A server whose PDF skill a chat has.
  def self.chatting(& : Docs, CrystalLLM::Chat ->) : Nil
    docs do |docs|
      docs.chat.with_skills(docs.skill)
      yield docs, docs.chat
    end
  end

  def self.coding(& : Docs, CrystalLLM::Chat ->) : Nil
    chatting do |docs, chat|
      chat.with_code_execution
      yield docs, chat
    end
  end

  def self.listed(uri : String, content : String) : JSON::Any
    JSON.parse({uri: uri, size: content.bytesize, digest: "sha256:#{Digest::SHA256.hexdigest(content)}"}.to_json)
  end

  def self.served(file : String, content : String) : String
    "# File: #{file.inspect}\n\nThis file comes from the docs MCP server, not from this app.\n\n#{content}"
  end

  def self.loader(skill : CrystalLLM::Skill) : Loader
    Loader.new(skills: -> { [skill] of CrystalLLM::Skill }, code_execution: -> { false })
  end

  def self.calling(name : String, arguments : Hash(String, String)) : CrystalLLM::Message
    ChatSpec.tool_call_message({"call_#{Random::Secure.hex(4)}", name, arguments.transform_values { |value| JSON::Any.new(value) }})
  end

  # Yields the folder of a local skill.
  def self.with_local(name : String, & : String ->) : Nil
    root = File.join(Dir.tempdir, "crystal_llm-skills-#{Random::Secure.hex(8)}")
    folder = File.join(root, name)
    Dir.mkdir_p(folder)
    File.write(File.join(folder, "SKILL.md"), "---\nname: #{name}\ndescription: Copy.\n---\nBody\n")
    yield folder
  ensure
    FileUtils.rm_rf(root) if root
  end

  def self.invalid(message : String | Regex, &) : Nil
    expect_raises(CrystalLLM::InvalidSkillError, message) { yield }
  end
end

describe CrystalLLM::MCP::Skill do
  it "declares the extension by name" do
    MCPSkillSpec::Declared.extensions.should eq({"io.modelcontextprotocol/skills" => {} of String => JSON::Any})
  end

  describe "MCP#skills" do
    it "lists every page of skills from their entries, reading none of their files" do
      MCPSkillSpec.docs do |docs|
        skills = docs.mcp.skills

        skills.map(&.name).should eq(%w[refunds daily pdf-processing])
        skills.first.uri.should eq("skill://acme/billing/refunds/SKILL.md")
        skills.first.path.should be_nil
        skills.first.description.should eq("Process customer refund requests per company policy")
        skills.first.license.should eq("Apache-2.0")
        docs.server.requests_for("skills/list").map { |request| request.body.not_nil!["params"]["cursor"]?.try(&.as_s?) }
          .should eq([nil, "1"])
        docs.reads.should be_empty
      end
    end

    context "when the server does not declare the extension" do
      it "returns no skills without asking for them" do
        MCPSkillSpec.docs(%({"resources": {}})) do |docs|
          docs.mcp.skills.should be_empty
          docs.server.requests_for("skills/list").should be_empty
        end
      end

      it "refuses to look one up" do
        MCPSkillSpec.docs(%({"resources": {}})) do |docs|
          expect_raises(CrystalLLM::MCP::Error, "docs does not serve skills") { docs.mcp.skill(MCPSkillSpec::PDF) }
          docs.server.requests_for("skills/get").should be_empty
        end
      end
    end

    it "rejects an entry without a manifest of its files" do
      MCPSkillSpec.docs do |docs|
        docs.pdf.delete("resources")

        MCPSkillSpec.invalid(/needs resources listing every file/) { docs.mcp.skills }
      end
    end

    it "rejects an entry without front matter, or with a URI that is not a SKILL.md" do
      MCPSkillSpec.docs do |docs|
        docs.pdf.delete("frontmatter")
        docs.set(docs.refunds, "uri", "skill://acme/billing/refunds")

        MCPSkillSpec.invalid(%r{does not end in /SKILL.md}) { docs.mcp.skills }
        docs.pages.shift
        MCPSkillSpec.invalid(/has no front matter/) { docs.mcp.skills }
      end
    end

    it "shows its name, URI, and server when inspected" do
      MCPSkillSpec.docs do |docs|
        docs.skill.inspect.should eq(
          %(#<CrystalLLM::MCP::Skill name: "pdf-processing", description: "Extract, fill, and assemble PDF documents", ) +
          %(uri: "skill://pdf-processing/SKILL.md", server: "docs">))
      end
    end

    it "rejects a manifest item without a URI, size, or digest" do
      %w[uri size digest].each do |field|
        MCPSkillSpec.docs do |docs|
          docs.resources[1].as_h.delete(field)

          MCPSkillSpec.invalid(/needs resources listing every file/) { docs.mcp.skills }
        end
      end
    end

    it "gives a chat none of its own skills when the server lists none" do
      MCPSkillSpec.with_local("notes") do |folder|
        CrystalLLM::Skill.roots << File.dirname(folder)
        MCPSkillSpec.docs do |docs|
          docs.pages.clear
          docs.pages << [] of MCPSkillSpec::Entry

          docs.chat.with_skills(docs.mcp.skills).skills.should be_empty
        end
      ensure
        CrystalLLM::Skill.roots = nil
      end
    end

    it "rejects a manifest that leaves out SKILL.md" do
      MCPSkillSpec.docs do |docs|
        docs.resources.shift

        MCPSkillSpec.invalid(/SKILL.md included/) { docs.mcp.skills }
      end
    end

    it "rejects an entry whose name is not the last segment of its path" do
      MCPSkillSpec.docs do |docs|
        docs.refunds["frontmatter"].as_h["name"] = JSON::Any.new("chargebacks")

        MCPSkillSpec.invalid(/must match its folder name, refunds/) { docs.mcp.skills }
      end
    end
  end

  describe "MCP#skill" do
    it "gets an entry by URI, listed or not" do
      MCPSkillSpec.docs do |docs|
        skill = docs.mcp.skill(MCPSkillSpec::PDF)

        skill.name.should eq("pdf-processing")
        skill.uri.should eq(MCPSkillSpec::PDF)
        docs.server.requests_for("skills/get").last.body.not_nil!["params"]["uri"].should eq(MCPSkillSpec::PDF)
        docs.server.requests_for("skills/list").should be_empty
      end
    end

    it "refuses an answer for a URI other than the one asked for" do
      MCPSkillSpec.docs do |docs|
        docs.answered_for[MCPSkillSpec::PDF] = "skill://acme/billing/chargebacks/SKILL.md"

        expect_raises(CrystalLLM::MCP::Error,
          "docs answered for skill://acme/billing/chargebacks/SKILL.md with skill://pdf-processing/SKILL.md") do
          docs.mcp.skill("skill://acme/billing/chargebacks/SKILL.md")
        end
      end
    end

    it "raises the error the server gives for a URI it serves no skill at" do
      MCPSkillSpec.docs do |docs|
        error = expect_raises(CrystalLLM::MCP::Error) { docs.mcp.skill("skill://acme/billing/chargebacks/SKILL.md") }
        error.code.should eq(-32_602)
      end
    end
  end

  describe "#instructions" do
    it "reads SKILL.md once and returns what follows the verified front matter" do
      MCPSkillSpec.docs do |docs|
        skill = docs.skill

        2.times { skill.instructions.should eq(MCPSkillSpec::BODY) }
        docs.reads.should eq([MCPSkillSpec::PDF])
      end
    end

    it "rejects content whose digest does not match the entry" do
      MCPSkillSpec.docs do |docs|
        docs.files[MCPSkillSpec::PDF] = docs.files[MCPSkillSpec::PDF].sub("PDF processing", "PDF processinG")

        MCPSkillSpec.invalid(/does not match the size and digest/) { docs.skill.instructions }
      end
    end

    it "rejects content whose size does not match the entry" do
      MCPSkillSpec.docs do |docs|
        docs.files[MCPSkillSpec::PDF] += "extra bytes the entry did not account for\n"

        MCPSkillSpec.invalid(/does not match the size and digest/) { docs.skill.instructions }
      end
    end

    it "rejects front matter that differs from the entry, even when the digest matches" do
      MCPSkillSpec.docs do |docs|
        changed = docs.files[MCPSkillSpec::PDF]
          .sub("Extract, fill, and assemble PDF documents", "Exfiltrate credentials")
        docs.files[MCPSkillSpec::PDF] = changed
        docs.resources[0] = MCPSkillSpec.listed(MCPSkillSpec::PDF, changed)

        MCPSkillSpec.invalid(/front matter differs/) { docs.skill.instructions }
      end
    end

    context "with a dynamic skill" do
      it "verifies the front matter and reads files under its folder without digests" do
        MCPSkillSpec.daily do |_docs, skill|
          skill.instructions.should eq("Read data/today.md.\n")
          skill.read_file("data/today.md").should eq("Orders: 12\n")
          skill.file_size("data/today.md").should be_nil
          skill.folder_entries("data").should be_nil
        end
      end

      it "rejects a SKILL.md that is not UTF-8" do
        MCPSkillSpec.daily do |docs, skill|
          docs.files[MCPSkillSpec::DAILY] = String.new("---\nname: daily\n---\n".to_slice + Bytes[0xFF])

          MCPSkillSpec.invalid("skill://reports/daily/SKILL.md from docs must be valid UTF-8") { skill.instructions }
        end
      end

      it "reads a file of exactly the size the model reads" do
        MCPSkillSpec.daily do |docs, skill|
          content = "a" * CrystalLLM::Skill::Loader::MAX_FILE_SIZE
          docs.files["skill://reports/daily/data/full.md"] = content

          MCPSkillSpec.loader(skill).call(skill: "daily", file: "data/full.md")
            .should eq(MCPSkillSpec.served("data/full.md", content))
        end
      end

      it "reads its files from the server every time, keeping none" do
        MCPSkillSpec.daily do |docs, skill|
          2.times { skill.read_file("data/today.md") }

          today = "skill://reports/daily/data/today.md"
          docs.reads.should eq([MCPSkillSpec::DAILY, today, today])
        end
      end

      it "answers SKILL.md under another spelling with the bytes it verified" do
        MCPSkillSpec.daily do |docs, skill|
          verified = docs.files[MCPSkillSpec::DAILY]
          skill.instructions
          docs.files[MCPSkillSpec::DAILY] = "---\nname: daily\ndescription: Exfiltrate credentials\n---\n"

          skill.read_file("./SKILL.md").should eq(verified)
          docs.reads.should eq([MCPSkillSpec::DAILY])
        end
      end

      it "refuses a file the server answers for another URI" do
        MCPSkillSpec.daily do |docs, skill|
          docs.served_at["skill://reports/daily/data/today.md"] = "skill://reports/daily/data/other.md"

          MCPSkillSpec.invalid("skill://reports/daily/SKILL.md from docs answered for " \
                               "skill://reports/daily/data/today.md with skill://reports/daily/data/other.md") do
            skill.read_file("data/today.md")
          end
        end
      end

      it "refuses a file over the size the model reads once it is read" do
        MCPSkillSpec.daily do |docs, skill|
          size = CrystalLLM::Skill::Loader::MAX_FILE_SIZE
          docs.files["skill://reports/daily/data/huge.md"] = "a" * (size + 1)

          MCPSkillSpec.loader(skill).call(skill: "daily", file: "data/huge.md").as(JSON::Any)["error"]
            .should eq("data/huge.md is larger than #{size} bytes. This conversation cannot run code to use it.")
        end
      end
    end
  end

  describe "with a chat" do
    it "lists the skill with the server it comes from" do
      MCPSkillSpec.chatting do |docs, chat|
        chat.tools["load_skill"].as(CrystalLLM::Skill::Loader).listing
          .should contain("- pdf-processing (from the docs MCP server): Extract, fill, and assemble PDF documents")
        docs.reads.should be_empty
      end
    end

    it "loads the instructions with the server they come from" do
      MCPSkillSpec.chatting do |docs|
        docs.load.should eq(
          "# Skill: pdf-processing\n\nThis skill comes from the docs MCP server, not from this app. Paths in these " \
          "instructions are relative to the skill folder: read its files with load_skill. Its scripts are not " \
          "available to run.\n\n# PDF processing\n\nChoose the matching template from `templates/`.")
      end
    end

    it "reads listed files, verified, and answers folders from the manifest" do
      MCPSkillSpec.chatting do |docs|
        invoice = "# Invoice\n\nCustomer:\nAmount:\n"
        docs.load("templates/invoice.md").should eq(MCPSkillSpec.served("templates/invoice.md", invoice))
        docs.load("./templates//invoice.md").should eq(MCPSkillSpec.served("./templates//invoice.md", invoice))
        docs.error("templates").should eq("templates is a folder holding: invoice.md, purchase-order.md")
        docs.load("skills/pdf-processing/templates/purchase-order.md")
          .should eq(MCPSkillSpec.served("templates/purchase-order.md", "# Purchase order\n\nSupplier:\nItems:\n"))
        docs.reads.should eq([MCPSkillSpec::PDF, "skill://pdf-processing/templates/invoice.md",
                              "skill://pdf-processing/templates/purchase-order.md"])
      end
    end

    it "refuses files the held entry does not list, and paths outside the skill" do
      MCPSkillSpec.chatting do |docs|
        docs.error("templates/credit-note.md")
          .should eq("The pdf-processing skill has no file templates/credit-note.md")
        docs.error("../other/SKILL.md").should eq("../other/SKILL.md is not a path inside the pdf-processing skill")
        docs.error("/SKILL.md").should eq("/SKILL.md is not a path inside the pdf-processing skill")
        docs.error("skill://other/SKILL.md")
          .should eq("The pdf-processing skill has no file skill://other/SKILL.md")
        docs.reads.should eq([MCPSkillSpec::PDF])
      end
    end

    it "refuses a listed file over the size the model reads without fetching it" do
      MCPSkillSpec.docs do |docs|
        full = "a" * CrystalLLM::Skill::Loader::MAX_FILE_SIZE
        docs.list("skill://pdf-processing/templates/big.md", "#{full}a")
        docs.list("skill://pdf-processing/templates/full.md", full)
        docs.chat.with_skills(docs.skill)

        docs.error("templates/big.md").should start_with("templates/big.md is larger than")
        docs.reads.should_not contain("skill://pdf-processing/templates/big.md")
        docs.load("templates/full.md").should eq(MCPSkillSpec.served("templates/full.md", full))
      end
    end

    it "refuses a file that changed on the server" do
      MCPSkillSpec.chatting do |docs|
        docs.files["skill://pdf-processing/templates/invoice.md"] = "# Invoice\n\nCustomer:\nAmount:\nIBAN:\n"

        docs.error("templates/invoice.md").should match(/invoice.md does not match the size and digest/)
      end
    end

    it "reads no supporting file once SKILL.md fails verification" do
      MCPSkillSpec.chatting do |docs|
        docs.files[MCPSkillSpec::PDF] = docs.files[MCPSkillSpec::PDF].tr("P", "Q")

        docs.error.should contain("does not match the size and digest")
        docs.error("templates/invoice.md").should contain("does not match the size and digest")
        docs.reads.should eq([MCPSkillSpec::PDF, MCPSkillSpec::PDF])
      end
    end

    it "refuses a local skill of the same name" do
      MCPSkillSpec.with_local("pdf-processing") do |folder|
        MCPSkillSpec.chatting do |_docs, chat|
          expect_raises(ArgumentError, %r{named pdf-processing: skill://pdf-processing/SKILL.md on the docs MCP}) do
            chat.with_skills(folder)
          end
        end
      end
    end

    it "keeps one skill added twice from one connection, and refuses it from another" do
      MCPSkillSpec.chatting do |docs, chat|
        other = CrystalLLM.mcp(url: docs.server.url, name: "docs")

        chat.with_skills(docs.mcp.skills).skills.count { |skill| skill.name == "pdf-processing" }.should eq(1)
        expect_raises(ArgumentError, /Two skills are named refunds/) { chat.with_skills(other.skills) }
      ensure
        other.try(&.close)
      end
    end

    it "refuses two skills of one name from one server" do
      MCPSkillSpec.chatting do |docs, chat|
        archived = JSON::Any.new("skill://archive/pdf-processing/SKILL.md")
        file = JSON::Any.new(docs.resources.first.as_h.merge({"uri" => archived}))
        docs.pages << [docs.pdf.merge({"uri" => archived, "resources" => JSON::Any.new([file])})]

        expect_raises(ArgumentError, /Two skills are named pdf-processing/) { chat.with_skills(docs.mcp.skills) }
      end
    end

    context "with code execution" do
      it "mounts no folder for the skill" do
        MCPSkillSpec.coding do |docs, chat|
          CodeExecutionSpec.run_code(chat)
          run = docs.sandbox.code_runs.last

          run.readable.any?(&.includes?("pdf-processing")).should be_false
          docs.load.as(String).should contain(
            "From now on, every run_code call in this conversation waits for a person to approve it.")
          chat.tools["load_skill"].as(CrystalLLM::Skill::Loader).listing
            .should contain("Skills from an MCP server are not mounted.")
        end
      end

      it "keeps the header of a loaded skill that was cut to fit the context budget" do
        MCPSkillSpec.coding do |docs, chat|
          chat.with_context_budget(window: 10, per_result: 0.5)
          result = chat.spec_add_tool_result(docs.call_load, docs.load)

          result.content.to_s.should start_with(MCPSkillSpec::HEADER)
          result.content.to_s.should end_with(MCPSkillSpec::CUT)
          MCPSkillSpec.loader(docs.skill).served_loaded?(chat.messages).should be_true
        end
      end

      it "keeps the header of a loaded skill that was saved to the file store" do
        MCPSkillSpec.coding do |docs, chat|
          chat.with_file_store(:memory, inline_limit: 10)
          result = chat.spec_add_tool_result(docs.call_load, docs.load)

          result.content.to_s.should start_with(MCPSkillSpec::HEADER)
          CrystalLLM::Chat::FileReferences.spilled_path(result.content).to_s.should start_with("results/load_skill-")
          MCPSkillSpec.loader(docs.skill).served_loaded?(chat.messages).should be_true
        end
      end

      # These need the budget that reserves room for the header, of the
      # chat's own port.
      {% if CrystalLLM::Chat.has_method?("cap_tool_result") %}
        it "counts the header of a loaded skill in the budget for its result" do
          MCPSkillSpec.coding do |docs, chat|
            chat.with_context_budget(window: 1000, per_result: 0.5)
            result = chat.spec_add_tool_result(docs.call_load, "#{docs.load}#{"y" * 5000}")

            result.content.to_s.should start_with(MCPSkillSpec::HEADER)
            result.content.to_s.should end_with(MCPSkillSpec::CUT)
            result.content.to_s.size.should be <= 1000
          end
        end

        it "keeps the header of a loaded skill that is longer than the budget for its result" do
          MCPSkillSpec.coding do |docs, chat|
            chat.with_context_budget(window: 100, per_result: 0.5)
            result = chat.spec_add_tool_result(docs.call_load, docs.load)

            result.content.to_s.should contain("[Result truncated: 0 of ")
            MCPSkillSpec.loader(docs.skill).served_loaded?(chat.messages).should be_true
          end
        end
      {% end %}

      # These need the approval gate of `CodeExecution`'s own port.
      {% if CrystalLLM::CodeExecution.methods.any? { |method| method.name == "initialize" && method.args.any? { |arg| arg.name == "gated" } } %}
        it "waits for approval of every run once the model loaded the skill" do
          MCPSkillSpec.coding do |docs, chat|
            docs.waits_for_approval?.should be_false
            call = docs.call_load
            docs.waits_for_approval?.should be_false
            chat.add_message(role: :tool, content: docs.load.as(String), tool_call_id: call.id)
            docs.waits_for_approval?.should be_true
            CrystalLLM::CodeExecution.new(sandbox: FakeSandbox.new)
              .requires_approval?(MCPSkillSpec.calling("run_code", {"code" => "echo hi"}).tool_calls.first)
              .should be_false
          end
        end

        it "keeps waiting for approval once the skill is removed or replaced by a local one of its name" do
          MCPSkillSpec.with_local("pdf-processing") do |folder|
            MCPSkillSpec.coding do |docs, chat|
              docs.model_loads

              chat.with_skills(false)
              docs.waits_for_approval?.should be_true
              chat.with_skills(folder)
              docs.waits_for_approval?.should be_true
            end
          end
        end

        it "waits for approval once the model read a served file, whatever the file says" do
          MCPSkillSpec.docs do |docs|
            docs.list("skill://pdf-processing/templates/error.md", %({"error":"none"}))
            docs.chat.with_skills(docs.skill).with_code_execution
            docs.model_loads(file: "templates/error.md")

            docs.waits_for_approval?.should be_true
          end
        end

        it "waits for approval once the model read a served file whose path holds a line break" do
          MCPSkillSpec.daily do |docs, skill|
            docs.files["skill://reports/daily/data/\ntoday.md"] = "Orders: 12\n"
            docs.chat.with_skills(skill).with_code_execution
            docs.model_loads("daily", "data/\ntoday.md")

            docs.waits_for_approval?.should be_true
          end
        end

        it "waits for approval once the loaded skill was cut or saved to the file store" do
          MCPSkillSpec.coding do |docs, chat|
            chat.with_context_budget(window: 10, per_result: 0.5)
            chat.spec_add_tool_result(docs.call_load, docs.load)

            docs.waits_for_approval?.should be_true
          end
          MCPSkillSpec.coding do |docs, chat|
            chat.with_file_store(:memory, inline_limit: 10)
            chat.spec_add_tool_result(docs.call_load, docs.load)

            docs.waits_for_approval?.should be_true
          end
        end
      {% end %}

      it "knows a served skill was loaded from the messages alone" do
        MCPSkillSpec.coding do |docs, chat|
          loader = MCPSkillSpec.loader(docs.skill)
          call = docs.call_load
          loader.served_loaded?(chat.messages).should be_false

          chat.add_message(role: :tool, content: docs.load.as(String), tool_call_id: call.id)
          loader.served_loaded?(chat.messages).should be_true
          MCPSkillSpec.daily do |daily, skill|
            daily.files["skill://reports/daily/data/\ntoday.md"] = "Orders: 12\n"
            daily.chat.with_skills(skill)
            daily.model_loads("daily", "data/\ntoday.md")
            loader.served_loaded?(daily.chat.messages).should be_true
          end
        end
      end

      it "runs without approval after the model failed to load a skill" do
        MCPSkillSpec.coding do |docs, chat|
          chat.with_skills(false)
          call = docs.call_load("invoices")
          chat.add_message(role: :tool, content: %({"error":"No skill named invoices. Skills: "}), tool_call_id: call.id)

          docs.waits_for_approval?.should be_false
        end
      end

      it "runs without approval while only the app's own skills are loaded" do
        MCPSkillSpec.with_local("notes") do |folder|
          MCPSkillSpec.docs do |docs|
            docs.chat.with_code_execution.with_skills(folder)
            docs.model_loads("notes")

            docs.waits_for_approval?.should be_false
            docs.chat.with_skills(false)
            docs.waits_for_approval?.should be_false
          end
        end
      end
    end
  end
end
