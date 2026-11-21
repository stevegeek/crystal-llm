# ported from spec/ruby_llm/mcp/resource_template_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"
require "../support/mcp_helpers"

describe CrystalLLM::MCP::ResourceTemplate do
  {
    {"file:///{path}", %({"path": "docs/README.md"})}                                 => "file:///docs%2FREADME.md",
    {"file:///{+path}", %({"path": "docs/README.md"})}                                => "file:///docs/README.md",
    {"repo://{owner}/{repo}", %({"owner": "crmne", "repo": "ruby llm"})}              => "repo://crmne/ruby%20llm",
    {"search{?q,limit}", %({"q": "mcp", "limit": 5})}                                 => "search?q=mcp&limit=5",
    {"items{/id}", %({"id": 42})}                                                     => "items/42",
    {"file:///{path}", %({})}                                                         => "file:///",
    {"{{name}}", %({"name": "x"})}                                                    => "{x}",
    {"file:///{path*}", %({"path": "README.md"})}                                     => "file:///README.md",
    {"items{/path*}", %({"path": ["a", "b"]})}                                        => "items/a/b",
    {"items{/path}", %({"path": ["a", "b"]})}                                         => "items/a,b",
    {"search{?tags*}", %({"tags": ["x", "y"]})}                                       => "search?tags=x&tags=y",
    {"id/{id:3}", %({"id": "abcdef"})}                                                => "id/abc",
    {"search{?q,lang}", %({"q": "ruby", "lang": null})}                               => "search?q=ruby",
    {"search{?q,tags}", %({"q": "ruby", "tags": []})}                                 => "search?q=ruby",
    {"search{?q,lang}", %({"q": "ruby", "lang": ""})}                                 => "search?q=ruby&lang=",
    {"file:///{root}{/dir,name}", %({"root": "app", "dir": null, "name": "Gemfile"})} => "file:///app/Gemfile",
  }.each do |(template, variables), expanded|
    it "expands #{template} with #{variables}" do
      CrystalLLM::MCP::ResourceTemplate.expand(template, JSON.parse(variables).as_h).should eq(expanded)
    end
  end

  # Crystal-only: a template a server lists, and its completions.
  describe "beyond ruby_llm's examples" do
    it "reads what the server lists and asks it to complete a variable" do
      files = CrystalLLM.mcp(command: MCPSpec.command)
      template = files.resource_templates.first

      template.uri.should eq("file:///project/{+path}")
      template.name.should eq("Project files")
      template.title.should be_nil
      template.description.should be_nil
      template.mime_type.should be_nil
      template.inspect.should contain("file:///project/{+path}")
      template.suggest(path: "ru").should eq(["ruby", "rust"])
    ensure
      files.try(&.close)
    end
  end
end
