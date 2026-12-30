# ported from spec/ruby_llm/code_execution/node_installation_spec.rb @ ruby_llm 2.3.0
# The examples that ask the `node` on the PATH are pending where there is
# none; the others run a shell script in its place, or name a program that
# does not exist.
# Not ported: nothing.

require "../spec_helper"
require "../support/code_execution_helpers"

module NodeInstallationSpec
  def self.node! : Nil
    available = begin
      Process.run("node", ["-e", "0"]).success?
    rescue IO::Error
      false
    end
    pending!("node is not on the PATH") unless available
  end

  def self.executable : String
    File.realpath(`node -p process.execPath`.strip)
  end

  def self.version : String
    `node -p process.version`.strip
  end

  def self.fake_node(path : String, script : String) : String
    File.write(path, "#!/bin/sh\n#{script}\n", perm: 0o755)
    path
  end
end

private alias S = NodeInstallationSpec

describe CrystalLLM::CodeExecution::NodeInstallation do
  it "finds the node executable behind the PATH's node, and the installation around it" do
    S.node!
    node = CrystalLLM::CodeExecution::NodeInstallation.new

    node.bin_dir.should eq(File.dirname(S.executable))
    node.readable.first.should eq(File.dirname(File.dirname(S.executable)))
    node.version.should eq(S.version)
  end

  it "mounts the config file of the shared OpenSSL node links, since node won't start without it" do
    CodeExecutionSpec.with_directory do |root|
      ["node/bin", "openssl/lib", "etc"].each { |path| Dir.mkdir_p(File.join(root, path)) }
      config = File.join(root, "etc", "openssl.cnf")
      File.write(config, "")
      libcrypto = File.join(root, "openssl", "lib", "libcrypto.dylib")
      File.write(libcrypto, "\x00\xCFOPENSSLDIR: \"#{File.dirname(config)}\"\x00")
      unrelated = File.join(root, "openssl", "lib", "libcrypto-unrelated.dylib")
      File.write(unrelated, "\x00\xCF")
      unconfigured = File.join(root, "openssl", "lib", "libcrypto-unconfigured.dylib")
      File.write(unconfigured, "OPENSSLDIR: \"#{File.join(root, "missing")}\"")
      node = File.join(root, "node", "bin", "node")
      libraries = [libcrypto, unrelated, unconfigured, "/usr/lib/libcrypto.46.dylib"]
      S.fake_node(node, "printf '%s' '#{{node, "v24.0.0", libraries}.to_json}'")

      CrystalLLM::CodeExecution::NodeInstallation.new(node: node).readable
        .should eq([File.join(root, "node"), config])
    end
  end

  it "still finds a node whose process.report is missing" do
    S.node!
    CodeExecutionSpec.with_directory do |root|
      preload = File.join(root, "no-report.js")
      File.write(preload, "delete process.report;")
      node = S.fake_node(File.join(root, "node"), "exec '#{S.executable}' --require '#{preload}' \"$@\"")

      installation = CrystalLLM::CodeExecution::NodeInstallation.new(node: node)

      installation.version.should eq(S.version)
      installation.readable.should eq([File.dirname(File.dirname(S.executable))])
    end
  end

  it "has nothing to mount when node fails" do
    CodeExecutionSpec.with_directory do |root|
      node = CrystalLLM::CodeExecution::NodeInstallation.new(node: S.fake_node(File.join(root, "node"), "exit 1"))

      {node.version, node.readable}.should eq({nil, [] of String})
    end
  end

  it "has nothing to mount without node" do
    node = CrystalLLM::CodeExecution::NodeInstallation.new(node: "crystal_llm-missing-node")

    {node.prefix, node.bin_dir, node.version, node.readable}.should eq({nil, nil, nil, [] of String})
  end
end
