# ported from spec/ruby_llm/models/aliases_spec.rb @ ruby_llm 2.3.0, plus resolution.

require "../spec_helper"

class CrystalLLM::Models::Aliases
  class_property spec_loads = 0
  class_property? spec_slow = false

  def self.spec_forget : Nil
    @@aliases = nil
  end

  # Lets other fibers run while it loads.
  def self.load_aliases : Hash(String, Hash(String, String))
    return previous_def unless spec_slow?

    self.spec_loads += 1
    sleep 0.05.seconds
    previous_def
  end
end

describe CrystalLLM::Models::Aliases do
  aliases = CrystalLLM::Models::Aliases

  it "carries the alias map of the bundled aliases.json" do
    aliases.aliases.should eq(Hash(String, Hash(String, String)).from_json(File.read(aliases.aliases_file)))
    aliases.aliases.should_not be_empty
  end

  it "loads the aliases once" do
    aliases.aliases.should be(aliases.aliases)
    aliases.reload.should_not be(nil)
  end

  it "loads the aliases once when fibers ask for them together" do
    aliases.spec_loads = 0
    aliases.spec_slow = true
    aliases.spec_forget
    results = Channel(Hash(String, Hash(String, String))).new(8)
    8.times { spawn { results.send(aliases.aliases) } }

    Array.new(8) { results.receive.object_id }.uniq!.size.should eq(1)
    aliases.spec_loads.should eq(1)
  ensure
    aliases.spec_slow = false
  end

  it "resolves an alias to the provider's own id" do
    name, providers = aliases.aliases.first
    provider, id = providers.first

    aliases.resolve(name, provider).should eq(id)
    aliases.resolve(name, provider.to_s).should eq(id)
    aliases.resolve(name).should eq(providers.values.first)
  end

  it "returns the id unchanged when there is nothing to resolve" do
    name = aliases.aliases.first_key
    aliases.resolve("no-such-alias").should eq("no-such-alias")
    aliases.resolve("no-such-alias", "openai").should eq("no-such-alias")
    aliases.resolve(name, "no-such-provider").should eq(name)
  end
end
