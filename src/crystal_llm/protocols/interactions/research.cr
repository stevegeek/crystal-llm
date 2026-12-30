# ported from lib/ruby_llm/protocols/interactions/research.rb @ ruby_llm 2.3.0
require "json"
require "../../protocol/research_jobs"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Single-turn hosted Deep Research through Interactions. The agent runs
      # in the background as one stored interaction, and no later request
      # continues it.
      #
      # Divergence from ruby_llm: the usage is read by
      # `parse_research_tokens`, the seam `Protocol::ResearchJobs` declares
      # in place of `parse_research_usage`.
      class Research < Interactions
        include Protocol::ResearchJobs

        private STATUSES = {
          "queued" => "pending", "in_progress" => "pending", "completed" => "completed",
          "incomplete" => "incomplete", "budget_exceeded" => "incomplete",
          "failed" => "failed", "cancelled" => "cancelled",
        }

        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["mcp"] = Support::JSONValue.object(tool: {type: "mcp_server"})
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "google_search"})
          aliases
        end

        private OPTIONS     = %w[agent_config service_tier]
        private MCP_OPTIONS = %w[type name url headers allowed_tools]

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        private def research_jobs_url : String
          "interactions"
        end

        private def research_statuses : Hash(String, String)
          STATUSES
        end

        private def research_options : Array(String)
          OPTIONS
        end

        private def research_agent(data : JSON::Any) : String?
          Support::JSONValue.string?(data["agent"]?)
        end

        private def research_job?(data : JSON::Any) : Bool
          super && !research_agent(data).to_s.empty?
        end

        private def render_research_payload(prompt : String, *, agent : String?, attachments : Array(Attachment),
                                            provider_options : Payload) : Payload
          json(agent: agent, input: render_interaction_content(prompt, attachments), background: true,
            stream: false).merge(render_research_options(provider_options))
        end

        private def merge_server_tool_entries(payload : Payload, entries : Array(JSON::Any)) : Nil
          entries.each do |entry|
            fields = entry.as_h?
            next unless fields && Support::JSONValue.string?(fields["type"]?) == "mcp_server"

            unsupported = fields.keys - MCP_OPTIONS
            next if unsupported.empty?

            raise ArgumentError.new("Research MCP does not support: #{unsupported.join(", ")}")
          end
          super(payload, entries)
        end

        private def parse_research_tokens(data : JSON::Any) : Tokens
          usage = JSON::Any.new(Support::JSONValue.presence(data["usage"]?).try(&.as_h) || Payload.new)
          counts = parse_interaction_usage(usage)
          Tokens.new(input: counts[:input_tokens], output: counts[:output_tokens],
            cache_read: counts[:cache_read_tokens], thinking: counts[:thinking_tokens],
            server_tool_use: parse_interaction_server_tool_use(usage))
        end

        private def parse_research_message(data : JSON::Any, response : Transport::Response,
                                           tokens : Tokens) : Message?
          status = data["status"].as_s == "completed" ? "completed" : "incomplete"
          state = JSON::Any.new(data.as_h.merge({"status" => JSON::Any.new(status)}))
          totals = {} of String => JSON::Any
          tokens.reported_cost.try { |total| totals["total"] = JSON::Any.new(total) }
          parse_completion_body(state, raw: response, model: nil, cost: Cost.from_h(totals, tokens: tokens))
        end
      end
    end
  end
end
