# ported from lib/ruby_llm/providers/openai/rerank.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Providers
    class OpenAI < Provider
      # The Jina-style rerank endpoint that OpenAI-compatible servers such as
      # llama.cpp and vLLM serve at /v1/rerank. OpenAI's own API has none.
      #
      # :nodoc:
      class Rerank < Protocols::ChatCompletions
        include Protocols::ChatCompletions::Rerank
      end
    end
  end
end
