# Safeguard: make any real external (non-localhost) HTTP request raise loudly so a
# test can never silently hit a live provider API.
ENV["CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK"] = "1"

# The proxy variables of whoever runs the suite never apply; an example that
# needs one sets it with `with_env`.
ENV.keys.each do |name|
  ENV.delete(name) if name.matches?(/\A(?:(?:cgi_)?https?|all|no)_proxy\z/i) || name == "REQUEST_METHOD"
end

require "spec"
# Before the shard: see the file.
require "./support/hash_subclass"
require "../src/crystal_llm"

module CrystalLLM
  # Spec-only: forget the global configuration and everything derived from it.
  def self.reset_for_spec! : Nil
    @@config = nil
    @@logger = nil
    Models.reset!
    Models.published_source = Models::Registry::PublishedSource.new
    Models.models_dev_catalog_fetcher = nil
    Accounting::Usage.ledger = nil
    Provider.providers.clear
    Provider.model_registry_files.clear
    Protocol::StoredUploads.files.clear
    Protocol::StoredUploads::DELETED.clear
    # Never read or write the cache file of whoever runs the suite.
    config.model_registry_file = nil
    # Quiet unless a spec captures the log.
    config.logger = ::Log.new("spec", nil, ::Log::Severity::None)
  end
end

Spec.before_each { CrystalLLM.reset_for_spec! }

# Parses a JSON object literal into registry-shaped data.
def json_hash(text : String) : Hash(String, JSON::Any)
  JSON.parse(text).as_h
end

# A model built from JSON registry data.
def model_from(text : String) : CrystalLLM::Model
  CrystalLLM::Model.new(json_hash(text))
end

# An HTTP response to attach to an error.
def http_response(status : Int32, body : String = "") : CrystalLLM::Transport::Response
  CrystalLLM::Transport::Response.new(status: status, body: body)
end

# Collects every event it sees, after the instrumented work ran.
class CaptureInstrumenter < CrystalLLM::Instrumenter
  getter events = [] of {String, CrystalLLM::Support::Instrumentation::Payload}

  def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                 &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
    result = block.call(payload)
    @events << {name, payload}
    result
  end
end

# Runs the block with *variables* set in the environment (nil unsets one),
# restoring them after.
def with_env(variables : Hash(String, _), &) : Nil
  saved = variables.keys.to_h { |name| {name, ENV[name]?} }
  variables.each { |name, value| ENV[name] = value }
  begin
    yield
  ensure
    saved.each { |name, value| ENV[name] = value }
  end
end

# Captures what CrystalLLM logs while the block runs.
def capture_log(& : ->) : String
  io = IO::Memory.new
  backend = Log::IOBackend.new(io, dispatcher: Log::DispatchMode::Sync)
  CrystalLLM.config.logger = Log.new("spec", backend, Log::Severity::Debug)
  yield
  io.to_s
end
