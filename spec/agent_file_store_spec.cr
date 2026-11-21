# ported from spec/ruby_llm/agent_file_store_spec.rb @ ruby_llm 2.2.3.
# ruby_llm builds a fresh anonymous agent class on OpenAI for each example;
# here each example has a named agent class on the scripted provider's
# model. Declarations ruby_llm expects to raise are made on throwaway
# classes, called through a variable. Inputs are typed Strings. The chat's
# inline limit, which ruby_llm reads with `instance_variable_get`, is read
# through a method this spec adds to Chat. The folder the "takes a folder
# path" agents share is fixed when the program starts, since their
# declarations run then.
# Not ported:
# - "takes no owner, which the chat decides": `file_store owner:` does not
#   compile.

require "./spec_helper"
require "file_utils"
require "./support/chat_helpers"

module AgentFileStoreSpec
  ROOT = File.join(Dir.tempdir, "crystal_llm-agent-files-#{Random::Secure.hex(8)}")

  class OwnStore < CrystalLLM::Agent
    model "scripted-1"
    file_store
  end

  class FromLambda < CrystalLLM::Agent
    model "scripted-1"
    inputs folder : String
    file_store -> { CrystalLLM::FileStore::Directory.new(File.join(folder, "chat")) }, inline_limit: 20
  end

  class ReadOnly < CrystalLLM::Agent
    model "scripted-1"
    file_store tools: :read
  end

  class Renaming < CrystalLLM::Agent
    model "scripted-1"
  end

  class InMemory < CrystalLLM::Agent
    model "scripted-1"
    file_store :memory
  end

  class Shared < CrystalLLM::Agent
    model "scripted-1"
    file_store File.join(AgentFileStoreSpec::ROOT, "shared")
  end

  class Separate < CrystalLLM::Agent
    model "scripted-1"
    inputs name : String
    file_store -> { File.join(AgentFileStoreSpec::ROOT, name) }
  end

  class Parent < CrystalLLM::Agent
    model "scripted-1"
    file_store
  end

  class Child < Parent
    file_store nil
  end

  class Redis < CrystalLLM::Agent
    model "scripted-1"
  end

  class Unasked < CrystalLLM::Agent
    model "scripted-1"
  end
end

class CrystalLLM::Chat
  # Spec-only: the inline limit of the chat's file store.
  def agent_file_store_spec_inline_limit : Int32 | Bool | Nil
    @file_references.try(&.inline_limit)
  end
end

describe CrystalLLM::Agent do
  before_each { ChatSpec.script }

  it "gives each chat a store of its own" do
    agent = AgentFileStoreSpec::OwnStore
    first = agent.new
    second = agent.new

    first.file_store.should be_a(CrystalLLM::FileStore::Memory)
    first.file_store.should_not be(second.file_store)
    first.tools.keys.should contain("read_file")
    first.tools.keys.should contain("write_file")
  end

  it "passes options, and builds the store with a lambda in the agent's scope" do
    root = File.join(Dir.tempdir, "crystal_llm-agent-files-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(root)
    begin
      agent = AgentFileStoreSpec::FromLambda

      chat = agent.new(folder: root)

      chat.file_store.as(CrystalLLM::FileStore::Directory).root.should eq(File.realpath(File.join(root, "chat")))
      chat.chat.agent_file_store_spec_inline_limit.should eq(20)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "gives chats only the file tools it names" do
    agent = AgentFileStoreSpec::ReadOnly
    renaming = AgentFileStoreSpec::Renaming

    agent.new.tools.keys.should eq(%w[list_files read_file search_files])
    expect_raises(ArgumentError, /tools: takes/) { renaming.file_store(tools: :rename) }
  end

  it "gives each chat a new store in memory with :memory" do
    agent = AgentFileStoreSpec::InMemory

    agent.new.file_store.should be_a(CrystalLLM::FileStore::Memory)
    agent.new.file_store.should_not be(agent.new.file_store)
  end

  it "takes a folder path, directly or from a lambda" do
    root = AgentFileStoreSpec::ROOT
    begin
      shared = AgentFileStoreSpec::Shared
      separate = AgentFileStoreSpec::Separate

      shared.new.file_store.as(CrystalLLM::FileStore::Directory).root
        .should eq(File.realpath(File.join(root, "shared")))
      separate.new(name: "one").file_store.as(CrystalLLM::FileStore::Directory).root
        .should eq(File.realpath(File.join(root, "one")))
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "removes the store for a subclass with nil" do
    child = AgentFileStoreSpec::Child

    child.new.file_store.should be_nil
  end

  it "refuses a store that is not one, and an inline_limit that is not one" do
    redis = AgentFileStoreSpec::Redis

    expect_raises(ArgumentError, /takes a folder path/) { redis.file_store(:redis) }
    expect_raises(ArgumentError, /positive number/) { CrystalLLM::Tool.inline_limit(0) }
  end

  it "has no store unless asked" do
    AgentFileStoreSpec::Unasked.new.file_store.should be_nil
  end
end
