# ported from spec/ruby_llm/configuration_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"

# A provider-style reopening, the way provider files declare their options.
class CrystalLLM::Configuration
  nilable_string_option spec_provider_api_key
  nilable_string_option spec_provider_api_base
  option spec_provider_credential_provider : String? = nil
end

# Stands for a user without a home directory.
module CrystalLLM::Support::Utils
  class_property? no_cache_directory = false

  def cache_directory : String?
    Utils.no_cache_directory? ? nil : previous_def
  end
end

describe CrystalLLM::Configuration do
  describe "defaults" do
    it "applies core default values" do
      config = CrystalLLM::Configuration.new

      config.default_model.should eq("gpt-6.1-sol")
      config.default_embedding_model.should eq("text-embedding-3-small")
      config.default_moderation_model.should eq("omni-moderation-latest")
      config.default_judgment_model.should eq("jev-latest")
      config.default_image_model.should eq("gpt-image-2")
      config.default_speech_model.should eq("gpt-4o-mini-tts-2025-12-15")
      config.default_transcription_model.should eq("gpt-transcribe")
      config.default_ocr_model.should eq("mistral-ocr-latest")
      config.default_video_model.should eq("grok-imagine-video-1.5")
      config.video_generation_timeout.should eq(600)
      config.video_generation_poll_interval.should eq(5)
      config.model_registry_file.should eq(CrystalLLM::Models::Registry.cache_path)
      config.model_registry_store.should be_nil
      config.request_timeout.should eq(300)
      config.connect_timeout.should be_nil
      config.stream_idle_timeout.should be_nil
      config.max_retries.should eq(3)
      config.retry_interval.should eq(0.1)
      config.retry_backoff_factor.should eq(2)
      config.retry_interval_randomness.should eq(0.5)
      config.retry_max_interval.should eq(30)
      config.http_proxy.should be_nil
      config.tool_concurrency.should be_false
      config.max_run_time.should eq(600)
      config.auto_upload_large_files.should be_true
      config.logger.should be_nil
      config.instrumenter.should be_nil
      config.deprecation_behavior.should eq("warn")
      config.redact_error_messages.should be_false
      config.split_think_tags.should be_false
      config.mcp_client_name.should eq("CrystalLLM")
      config.mcp_client_id.should be_nil
      config.sandbox_backend.should eq("bubblewrap")
      config.log_regexp_timeout.should eq(1.0)
    end

    it "keeps code execution packages in the user cache directory" do
      directory = CrystalLLM::Support::Utils.cache_directory.not_nil!
      CrystalLLM::Configuration.new.package_cache_dir.should eq(File.join(directory, "packages"))
    end

    it "has no package cache without a cache directory" do
      CrystalLLM::Support::Utils.no_cache_directory = true

      CrystalLLM::Configuration.new.package_cache_dir.should be_nil
    ensure
      CrystalLLM::Support::Utils.no_cache_directory = false
    end

    it "returns code execution files of up to 10 MB" do
      CrystalLLM::Configuration.new.code_execution_max_file_size.should eq(10 * 1024 * 1024)
    end

    it "exposes a discoverable options API" do
      options = CrystalLLM::Configuration.options

      options.should contain("default_model")
      options.should contain("request_timeout")
      options.should contain("spec_provider_api_key")
      options.should_not contain("revision")
      options.should_not contain("prices")
      options.should_not contain("copy")
    end

    it "normalizes blank strings to nil" do
      config = CrystalLLM::Configuration.new
      config.spec_provider_api_base = "   "
      config.http_proxy = ""

      config.spec_provider_api_base.should be_nil
      config.http_proxy.should be_nil
    end

    it "preserves non-blank strings" do
      config = CrystalLLM::Configuration.new
      config.spec_provider_api_base = "https://example.test/v1"
      config.spec_provider_api_base.should eq("https://example.test/v1")
    end

    it "keeps credentials and the proxy password out of inspect" do
      config = CrystalLLM::Configuration.new
      config.spec_provider_api_key = "sk-secret"
      config.http_proxy = "http://user:hunter2@proxy.test:8080"
      config.spec_provider_credential_provider = "vault"
      config.mcp_client_id = "https://client.test/id"

      config.inspect.should_not contain("sk-secret")
      config.inspect.should_not contain("hunter2")
      config.inspect.should_not contain("vault")
      config.inspect.should_not contain("client.test")
      config.inspect.should contain(%(@default_model="gpt-6.1-sol"))
      config.inspect.should start_with("#<CrystalLLM::Configuration ")
    end

    it "keeps TLS key material out of inspect" do
      config = CrystalLLM::Configuration.new
      config.ssl = {client_key: "PRIVATE-KEY-MATERIAL", ca_file: "/certs/internal-ca.pem"}

      config.inspect.should_not contain("PRIVATE-KEY-MATERIAL")
      config.ssl.inspect.should_not contain("PRIVATE-KEY-MATERIAL")
    end

    it "leaves body logging to the logger level" do
      CrystalLLM::Configuration.new.log_bodies.should be_nil
    end

    it "lists the credentials it holds as secret values" do
      config = CrystalLLM::Configuration.new
      config.spec_provider_api_key = "sk-secret"
      config.spec_provider_api_base = "https://example.test"

      config.secret_values.should eq(["sk-secret"])
    end

    it "has no vertexai_service_account_key option" do
      CrystalLLM::Configuration.options.should_not contain("vertexai_service_account_key")
    end

    it "treats Vertex AI credentials JSON as a secret" do
      config = CrystalLLM::Configuration.new
      config.vertexai_credentials = %({"type":"authorized_user","refresh_token":"refresh-secret"})

      config.secret_values.should contain(config.vertexai_credentials)
      config.inspect.should_not contain("refresh-secret")
    end
  end

  describe "#request_headers" do
    it "sends no request headers of its own" do
      CrystalLLM::Configuration.new.request_headers.should be_empty
    end

    it "keeps request headers as strings" do
      config = CrystalLLM::Configuration.new
      config.request_headers = {"X-Gateway-Key" => "gw-secret", "cf-aig-cache-ttl" => 3600}

      config.request_headers.should eq({"X-Gateway-Key" => "gw-secret", "cf-aig-cache-ttl" => "3600"})
    end

    it "keeps its own copy of the headers" do
      headers = {"X-Gateway-Key" => "gw-secret"}
      config = CrystalLLM::Configuration.new
      config.request_headers = headers
      headers["X-Gateway-Key"] = "changed"

      config.request_headers["X-Gateway-Key"].should eq("gw-secret")
    end

    it "leaves out request headers with blank values" do
      config = CrystalLLM::Configuration.new
      config.request_headers = {"X-Gateway-Key" => ENV["CRYSTAL_LLM_UNSET_GATEWAY_KEY"]?, "X-Tenant" => " "}

      config.request_headers.should be_empty
      config.secret_values.should be_empty
    end

    it "keeps request headers out of inspect" do
      config = CrystalLLM::Configuration.new
      config.request_headers = {"X-Gateway-Key" => "gw-secret"}

      config.inspect.should_not contain("gw-secret")
    end

    it "lists the values of credential request headers as secret values" do
      config = CrystalLLM::Configuration.new
      config.request_headers = {
        "X-Gateway-Key" => "gw-secret", "Authorization" => "Bearer gw", "cf-aig-authorization" => "Bearer cf",
        "x_api_token" => "tok", "cf-aig-cache-ttl" => "3600", "X-Monkey" => "banana",
      }

      config.secret_values.sort.should eq(["Bearer cf", "Bearer gw", "gw-secret", "tok"])
    end

    it "leaves the global request headers alone when a context sets its own" do
      CrystalLLM.configure { |global| global.request_headers = {"X-Gateway-Key" => "global"} }
      CrystalLLM.context { |context| context.request_headers = context.request_headers.merge({"X-Tenant" => "a"}) }
      CrystalLLM.context { |context| context.request_headers["X-Tenant"] = "b" }

      CrystalLLM.config.request_headers.should eq({"X-Gateway-Key" => "global"})
    end
  end

  describe "#revision" do
    it "counts assignments" do
      config = CrystalLLM::Configuration.new
      before = config.revision
      config.max_retries = 5
      config.http_proxy = nil
      config.revision.should eq(before + 2)
    end
  end

  describe "reading options by name" do
    it "reads String options and reports what is set" do
      config = CrystalLLM::Configuration.new
      config.spec_provider_api_key = "sk-secret"

      config["spec_provider_api_key"]?.should eq("sk-secret")
      config["spec_provider_api_base"]?.should be_nil
      config["no_such_option"]?.should be_nil
      config.configured?("spec_provider_api_key").should be_true
      config.configured?("spec_provider_api_base").should be_false
      config.configured?("auto_upload_large_files").should be_true
      config.configured?("redact_error_messages").should be_false
      config.configured?("no_such_option").should be_false
    end
  end

  describe "log_file" do
    it "defaults to STDOUT" do
      CrystalLLM::Configuration.new.log_file.should be(STDOUT)
    end

    it "uses the CRYSTAL_LLM_LOG_FILE environment variable when set" do
      ENV["CRYSTAL_LLM_LOG_FILE"] = "/tmp/crystal_llm.log"
      CrystalLLM::Configuration.new.log_file.should eq("/tmp/crystal_llm.log")
    ensure
      ENV.delete("CRYSTAL_LLM_LOG_FILE")
    end
  end

  describe "log_level" do
    it "is debug only when CRYSTAL_LLM_DEBUG says yes" do
      CrystalLLM::Configuration.new.log_level.should eq(Log::Severity::Info)
      ENV["CRYSTAL_LLM_DEBUG"] = "false"
      CrystalLLM::Configuration.new.log_level.should eq(Log::Severity::Info)
      ENV["CRYSTAL_LLM_DEBUG"] = " Yes "
      CrystalLLM::Configuration.new.log_level.should eq(Log::Severity::Debug)
    ensure
      ENV.delete("CRYSTAL_LLM_DEBUG")
    end
  end

  describe "removed 1.x options" do
    it "keeps 1.16 setup code working with a deprecation warning" do
      config = CrystalLLM::Configuration.new
      output = capture_log do
        config.model_registry_class = "Model"
        config.use_new_acts_as = true
      end

      output.should contain("config.model_registry_class is ignored in CrystalLLM 2.0")
      output.should contain("config.use_new_acts_as is ignored in CrystalLLM 2.0")
    end
  end

  describe "#price" do
    it "records prices per provider and model, merging later ones" do
      config = CrystalLLM::Configuration.new
      before = config.revision
      config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24, output_per_million: 1.44}}
      config.price "gpt-5.6-luna", provider: "azure", text_tokens: {standard: {output_per_million: 2}}

      config.prices.should eq({ {"azure", "gpt-5.6-luna"} => json_hash(
        %({"text_tokens": {"standard": {"input_per_million": 0.24, "output_per_million": 2}}})) })
      config.revision.should eq(before + 2)
    end

    it "rejects unknown and missing prices" do
      config = CrystalLLM::Configuration.new
      expect_raises(ArgumentError, "Unknown price category: inptu. Valid price categories: text_tokens") do
        config.price "m", provider: "azure", inptu: 1
      end
      expect_raises(ArgumentError, "No price given") { config.price "m", provider: "azure" }
      expect_raises(ArgumentError, "The text_tokens standard input_per_million must be a number") do
        config.price "m", provider: "azure", text_tokens: {standard: {input_per_million: "cheap"}}
      end
    end

    it "belongs to the global configuration: a copy raises" do
      copy = CrystalLLM::Configuration.new.dup
      expect_raises(CrystalLLM::ConfigurationError, "a context cannot price a model differently") do
        copy.price "m", provider: "azure", text_tokens: {standard: {input_per_million: 1}}
      end
    end
  end

  describe "#dup" do
    it "copies the options without sharing later changes" do
      config = CrystalLLM::Configuration.new
      config.spec_provider_api_key = "original"
      copy = config.dup
      copy.spec_provider_api_key = "changed"

      config.spec_provider_api_key.should eq("original")
      copy.default_model.should eq(config.default_model)
    end
  end
end

describe CrystalLLM do
  it "yields the global configuration" do
    CrystalLLM.configure { |config| config.max_retries = 7 }
    CrystalLLM.config.max_retries.should eq(7)
  end

  it "prefers the configured logger" do
    logger = Log.for("spec")
    CrystalLLM.config.logger = logger
    CrystalLLM.logger.should be(logger)
  end

  it "builds a logger from log_file and log_level" do
    path = File.tempname("crystal_llm", ".log")
    begin
      CrystalLLM.config.logger = nil
      CrystalLLM.config.log_file = path
      CrystalLLM.config.log_level = Log::Severity::Warn
      CrystalLLM.logger.info { "quiet" }
      CrystalLLM.logger.warn { "loud" }
      File.read(path).should contain("loud")
      File.read(path).should_not contain("quiet")
    ensure
      File.delete?(path)
    end
  end
end
