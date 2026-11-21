# ported from spec/ruby_llm/mcp/resource_spec.rb @ ruby_llm 2.2.3
require "base64"
require "../spec_helper"
require "../support/mcp_helpers"

# ruby_llm builds these resources with no MCP; one is needed here, and
# none of these examples reaches its server.
private def resource(uri : String, mime_type : String?, text : String = "# Policies") : CrystalLLM::MCP::Resource
  data = {"uri" => JSON::Any.new(uri), "text" => JSON::Any.new(text)}
  data["mimeType"] = JSON::Any.new(mime_type) if mime_type
  CrystalLLM::MCP::Resource.new(CrystalLLM.mcp(command: MCPSpec.command), data)
end

describe CrystalLLM::MCP::Resource do
  describe "#to_attachment" do
    it "takes the type the server reports when the URI has no extension" do
      readme = resource("file:///project/README", "text/plain").to_attachment
      readme.filename.should eq("README.txt")
      readme.mime_type.should eq("text/plain")
      readme.content.should eq("# Policies")

      report = resource("db://reports/42", "text/csv", "a,b\n").to_attachment
      report.filename.should eq("42.csv")
      report.mime_type.should eq("text/csv")
    end

    it "names a resource whose URI has no path" do
      attachment = resource("handbook://policies", "text/markdown").to_attachment

      attachment.filename.should eq("resource.md")
      attachment.mime_type.should eq("text/markdown")
    end

    it "keeps the name of a URI that has an extension" do
      attachment = resource("file:///project/README.md", "text/markdown").to_attachment

      attachment.filename.should eq("README.md")
      attachment.mime_type.should eq("text/markdown")
    end
  end

  # Crystal-only: the rest of the public surface.
  describe "beyond ruby_llm's examples" do
    it "reads what the server sent" do
      data = JSON.parse(%({"uri": "file:///project/README.md", "title": "Read me", "description": "The intro",
                           "mimeType": "text/markdown", "text": "# Hi", "_meta": {"com.example/size": 4}})).as_h
      readme = CrystalLLM::MCP::Resource.new(CrystalLLM.mcp(command: MCPSpec.command), data)

      readme.uri.should eq("file:///project/README.md")
      readme.name.should eq("README.md")
      readme.title.should eq("Read me")
      readme.description.should eq("The intro")
      readme.meta.should eq({"com.example/size" => JSON::Any.new(4_i64)})
      readme.content.should eq("# Hi")
      readme.to_blob.should eq("# Hi".to_slice)
      readme.inspect.should contain("file:///project/README.md")
    end

    it "decodes a binary resource" do
      data = {"uri" => JSON::Any.new("file:///logo.png"), "blob" => JSON::Any.new(Base64.strict_encode("PNG")),
              "mimeType" => JSON::Any.new("image/png")}
      logo = CrystalLLM::MCP::Resource.new(CrystalLLM.mcp(command: MCPSpec.command), data)

      logo.content.should eq("PNG")
      logo.to_attachment.filename.should eq("logo.png")
    end

    it "reads a listed resource from its server" do
      files = CrystalLLM.mcp(command: MCPSpec.command)
      readme = files.resources.find! { |listed| listed.uri == "file:///project/README.md" }

      readme.content.should eq("# Spec Project\n")
    ensure
      files.try(&.close)
    end

    it "saves its content" do
      path = File.tempname("resource", ".md")
      resource("file:///project/README.md", "text/markdown").save(path)

      File.read(path).should eq("# Policies")
    ensure
      File.delete(path) if path && File.exists?(path)
    end
  end
end
