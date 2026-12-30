# ported from lib/ruby_llm/protocols/perplexity/research.rb @ ruby_llm 2.3.0
require "json"
require "./agent"
require "../../protocol/research_jobs"

module CrystalLLM
  module Protocols
    module Perplexity
      # Single-turn hosted research through the Agent API's background mode.
      # The agent is an effort level, which bundles a model, search settings,
      # tools, and instructions. The run is stored so it can be polled, and no
      # later request continues it.
      class Research < Agent
        include Protocol::ResearchJobs

        private STATUSES = {
          "queued" => "pending", "in_progress" => "pending", "cancelling" => "pending",
          "completed" => "completed", "incomplete" => "incomplete",
          "failed" => "failed", "cancelled" => "cancelled",
        }
        private OPTIONS = %w[instructions max_output_tokens max_steps language_preference reasoning]

        def research_jobs_url : String
          @provider.as(Providers::Perplexity).agent_url
        end

        def research_statuses : Hash(String, String)
          STATUSES
        end

        def research_options : Array(String)
          OPTIONS
        end

        private def research_job_id(data : JSON::Any) : String?
          Support::JSONValue.string?(data["id"]?) || Support::JSONValue.string?(data["response_id"]?)
        end

        def research_agent(data : JSON::Any) : String?
          Support::JSONValue.string?(data["effort"]?)
        end

        private def research_job?(data : JSON::Any) : Bool
          super && data["background"]?.try(&.as_bool?) == true
        end

        def render_research_payload(prompt : String, *, agent : String?, attachments : Array(Attachment),
                                    provider_options : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          input = attachments.empty? ? json_value(prompt) : json_value([{role: "user", content: render_content(prompt, attachments)}])
          json(effort: agent, input: input, background: true, stream: false)
            .merge(render_research_options(provider_options))
        end

        def parse_research_tokens(data : JSON::Any) : Tokens
          usage = data["usage"]?
          tokens = parse_usage(usage)
          Tokens.new(input: tokens[:input_tokens], output: tokens[:output_tokens],
            cache_read: tokens[:cache_read_tokens], cache_write: tokens[:cache_write_tokens],
            thinking: tokens[:thinking_tokens], server_tool_use: parse_server_tool_use(data),
            reported_cost: usage_reported_cost(usage))
        end

        def parse_research_message(data : JSON::Any, response : Transport::Response, tokens : Tokens) : Message?
          parse_completion_body(data, raw: response)
        end
      end
    end
  end
end
