# ported from lib/ruby_llm/providers/hetzner/anthropic.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/anthropic"

module CrystalLLM
  module Providers
    class Hetzner < Provider
      # Hetzner's dialect of the Anthropic Messages API, which counts the
      # tokens of a request. Hetzner's servers can't fetch URLs, so remote
      # images travel inline.
      class Anthropic < Protocols::Anthropic
        include Protocols::Anthropic::InlineSources

        def count_tokens_url : String
          "messages/count_tokens"
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          inline_payload_sources(super)
        end
      end
    end
  end
end
