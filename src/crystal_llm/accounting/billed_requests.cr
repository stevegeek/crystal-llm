# ported from lib/ruby_llm/accounting/billed_requests.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Accounting
    # Usage and cost for an operation a provider bills per request through a
    # resource rather than a model, such as a search endpoint. Each billed
    # request counts as one search unit, priced under the resource's id
    # through `Configuration#price`. Includers define `model`.
    #
    # :nodoc:
    module BilledRequests
      include Usage::Result

      @provider : String
      @billed_requests : Int64?

      private def billed_tokens : Tokens
        return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

        Tokens.new(search_units: @billed_requests)
      end

      private def billed_cost : Cost
        return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

        Cost.new(tokens: billed_tokens, model: model_info, category: "search_units")
      end

      private def model_info : Model
        CrystalLLM.models.find(model, provider: @provider)
      rescue ModelNotFoundError
        Model.default(model, @provider)
      end
    end
  end
end
