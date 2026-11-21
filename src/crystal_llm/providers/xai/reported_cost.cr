# ported from lib/ruby_llm/providers/xai/reported_cost.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # :nodoc:
      module ReportedCost
        USD_PER_TICK = 1e-10

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          ticks = Support::JSONValue.float?(usage["cost_in_usd_ticks"]?)
          ticks ? ticks * USD_PER_TICK : nil
        end
      end
    end
  end
end
