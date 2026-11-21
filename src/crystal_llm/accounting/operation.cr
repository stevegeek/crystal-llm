# lib/ruby_llm/accounting/operation.rb @ ruby_llm 2.2.3 -- NOT PORTED YET.
#
# TODO(2.0 port): needs Context, Provider instances, and the standalone
# operation results (Embedding, Image, Moderation, ...) — ruby_llm's
# `Accounting::Operation` is the body those operations share:
#
# - `Operation.new(name, model, owner:, context: nil, provider: nil,
#   assume_model_exists: false, default: nil, operation: nil, category: nil,
#   usage: true, details: nil, report: nil, resolved: nil)` takes its
#   configuration from `context&.config || RubyLLM.config` and resolves
#   `[model, provider]`: from `resolved` (a Model; the provider is
#   `Provider.resolve!(resolved.provider).new(config)`), otherwise through
#   `Models.resolve(model, provider:, assume_model_exists:, config:, operation:,
#   default_model:)` when `operation` is given, or
#   `Models.resolve(model || default_model, provider:, assume_model_exists:,
#   config:)`, where `default_model` is `config.public_send(default)`.
# - `run(**fields) { |provider, model| ... }` instruments "<name>.ruby_llm" with
#   the payload `{provider: slug, provider_class: provider.name, model:
#   model&.id, model_info: model}` merged with `fields` and, unless `usage:
#   false`, `tokens: Tokens.new` and `cost: Cost.new(tokens:, model:,
#   category:)`; runs the block inside `Usage.owned_by(owner)`; then reports the
#   result on the event and returns it.
# - Reporting: `report.call(event, result)` when `report:` was given; otherwise
#   `event[:result] = result`, `event[:response_model] = result.model`,
#   `details&.call(event, result)`, and, unless `usage: false`,
#   `event[:tokens] = result.tokens` and `event[:cost] = result.cost`.
#
# Everything it needs from this layer exists (`Models.resolve`,
# `Usage.owned_by`, `CrystalLLM.instrument`, Tokens, Cost); the result types it
# puts on the event must join `Support::Instrumentation::Value` first.
