# ported from spec/ruby_llm/models_local_refresh_spec.rb @ ruby_llm 2.3.0
#
# Not ported:
# - ".refresh with remote_only: true excludes local providers": covered by
#   spec/models_refresh_spec.cr ("merges what configured providers list, and
#   keeps what nobody answered for": the local provider is never asked).
# - ".fetch_provider_models defaults to remote_only: true" and "can include
#   local providers with remote_only: false": covered by
#   spec/models_merge_spec.cr ("skips local providers unless asked for them").
# - "Ollama models integration responds to list_models" and "GPUStack models
#   integration responds to list_models": Ruby-only (`respond_to`); the
#   compiler checks it, and spec/providers/ollama_spec.cr and
#   spec/providers/gpustack/models_spec.cr call `list_models`.
# - "Ollama models integration can parse list models response": covered by
#   spec/providers/ollama_spec.cr ("claims nothing beyond the server defaults
#   when /api/show says nothing").
#
# Upstream stubs the provider fetch; here the local providers answer for
# themselves, SpecLocalProvider from memory and Ollama from a local server.
require "./spec_helper"
require "./support/fake_providers"
require "./support/compatible_providers"
require "file_utils"

private class LocalRefreshPublishedSource < CrystalLLM::Models::Registry::PublishedSource
  def initialize(@models : Array(CrystalLLM::Model))
    super()
  end

  def fetch(*, etag : String? = nil) : Result
    Result.new(@models, %("test-etag"), false)
  end
end

private def with_local_refresh_registry(& : ->) : Nil
  directory = File.tempname("crystal_llm_local_refresh_spec")
  Dir.mkdir_p(directory)
  begin
    CrystalLLM.config.model_registry_file = File.join(directory, "models.json")
    CrystalLLM::Models.published_source = LocalRefreshPublishedSource.new([registry_model("published", "gamma")])
    yield
  ensure
    FileUtils.rm_rf(directory)
  end
end

describe CrystalLLM::Models do
  describe "local provider model fetching" do
    describe ".refresh" do
      it "includes local providers with default parameters" do
        with_local_refresh_registry do
          CrystalLLM::Provider.register(:local, SpecLocalProvider)
          CrystalLLM.config.spec_local_api_base = "http://localhost"
          SpecLocalProvider.listing = [registry_model("local-new", "local")]

          CrystalLLM::Models.refresh

          CrystalLLM.models.by_provider(:local).map(&.id).should eq(["local-new"])
          CrystalLLM.models.find("published").provider.should eq("gamma")
        end
      end
    end

    describe "local provider model resolution" do
      it "assumes model exists for Ollama without warning after refresh" do
        listing = FakeLLM.json({data: [{id: "test-model", created: 1_234_567_890, owned_by: "library"}]})
        show = FakeLLM.json({capabilities: %w[completion tools]})
        CompatSpec.with_server(listing, show) do |base, _|
          with_local_refresh_registry do
            CrystalLLM::Provider.register(:ollama, CrystalLLM::Providers::Ollama)
            CompatSpec.configure(&.ollama_api_base=("#{base}/v1"))

            log = capture_log do
              CrystalLLM::Models.refresh

              chat = CrystalLLM.chat(provider: :ollama, model: "test-model")
              chat.model.id.should eq("test-model")
            end

            log.should_not contain("WARN")
          end
        end
      end

      it "assumes model exists for GPUStack without checking registry" do
        CrystalLLM::Provider.register(:gpustack, CrystalLLM::Providers::GPUStack)
        CrystalLLM.config.gpustack_api_base = "http://localhost:11444/v1"

        chat = CrystalLLM.chat(provider: :gpustack, model: "any-model")

        chat.model.id.should eq("any-model")
        chat.model.provider.should eq("gpustack")
      end
    end
  end
end
