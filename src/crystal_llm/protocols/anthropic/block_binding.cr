# ported from lib/ruby_llm/protocols/anthropic/block_binding.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # These Claude models bind a signed thinking block to the instructions,
      # tools, and messages it was written under, and refuse it once they
      # change. Dropping the block lets the model think that turn again.
      #
      # :nodoc:
      module BlockBinding
        BETA              = "thinking-binding-controls-2026-08-01"
        MODELS            = /claude-(?:(?:opus|sonnet)-5-[56]|haiku-5-5|(?:fable|mythos)-5-[12])/
        DROP_STALE_BLOCKS = {"prefix_mismatch_behavior" => JSON::Any.new("drop_block")}

        def self.binds?(model_id : String?) : Bool
          MODELS.matches?(model_id.to_s)
        end

        # Returns *thinking* with the binding added, or nil when thinking
        # is set to anything but adaptive, which the binding would replace.
        def self.apply(thinking : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)?
          return unless thinking.nil? || thinking["type"]?.try(&.as_s?) == "adaptive"

          bound = {"type" => JSON::Any.new("adaptive")}
          bound.merge!(thinking) if thinking
          bound["block_binding"] = JSON::Any.new(DROP_STALE_BLOCKS.dup)
          bound
        end
      end
    end
  end
end
