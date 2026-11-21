# ported from spec/ruby_llm/code_execution/node_installation_spec.rb @ ruby_llm 2.2.3
# Nothing is stubbed upstream: the first example asks the `node` on the
# PATH, and is pending where there is none; the second names a program
# that does not exist.
# Not ported: nothing.

require "../spec_helper"

describe CrystalLLM::CodeExecution::NodeInstallation do
  it "finds the node executable behind the PATH's node, and the installation around it" do
    available = begin
      Process.run("node", ["-e", "0"]).success?
    rescue IO::Error
      false
    end
    pending!("node is not on the PATH") unless available

    node = CrystalLLM::CodeExecution::NodeInstallation.new
    executable = File.realpath(`node -p process.execPath`.strip)

    node.bin_dir.should eq(File.dirname(executable))
    node.readable.should eq([File.dirname(File.dirname(executable))])
    node.version.should eq(`node -p process.version`.strip)
  end

  it "has nothing to mount without node" do
    node = CrystalLLM::CodeExecution::NodeInstallation.new(node: "crystal_llm-missing-node")

    {node.prefix, node.bin_dir, node.version, node.readable}.should eq({nil, nil, nil, [] of String})
  end
end
