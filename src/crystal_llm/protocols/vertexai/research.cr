# ported from lib/ruby_llm/protocols/vertexai/research.rb @ ruby_llm 2.2.3
require "json"
require "uri"
require "../interactions"

module CrystalLLM
  module Protocols
    module VertexAI
      # Single-turn hosted Deep Research through Vertex AI Interactions.
      #
      # Divergences from ruby_llm:
      # - What a submission or a poll reads is a `ResearchJob::State`, where
      #   ruby_llm builds a Hash of the same fields.
      # - The provider tools arrive as the entries `ResearchJob` normalized,
      #   or nil when none were asked for.
      class Research < Interactions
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

        private MCP_OPTIONS = %w[type name url headers allowed_tools]

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def create_research_job(prompt : String, *, agent : String?, with sources = nil,
                                provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)? = nil,
                                provider_options : Payload = Payload.new) : ResearchJob
          payload = render_research_payload(prompt, agent: agent, with: sources, provider_tools: provider_tools,
            provider_options: provider_options)
          url = research_url
          response = @connection.post(url, payload, idempotent: false)
          parse_research_job(response, agent: agent)
        end

        def find_research_job(id : String) : ResearchJob
          url = research_url(id)
          response = @connection.get(url)
          parse_research_job(response, id: id)
        end

        def refresh_research_job(job : ResearchJob, *, timeout : Float64? = nil) : ResearchJob::State
          url = research_url(job.id)
          limit = request_timeout(timeout)
          response = @connection.get(url) do |request|
            request.options.timeout = limit
          end
          parse_research_state(response)
        end

        def cancel_research_job(job : ResearchJob, *, timeout : Float64? = nil) : ResearchJob::State
          url = "#{research_url(job.id)}/cancel"
          limit = request_timeout(timeout)
          response = @connection.post(url, Payload.new, idempotent: false) do |request|
            request.options.timeout = limit
          end
          parse_research_state(response)
        end

        private def research_url(id : String? = nil) : String
          unless @config.vertexai_location == "global"
            raise ArgumentError.new(%(Vertex AI hosted research requires vertexai_location = "global"))
          end

          path = "#{(@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).location_path}/interactions"
          return path if id.nil?
          raise ArgumentError.new("Research job ID must not be empty") if id.empty?

          "#{path}/#{URI.encode_www_form(id)}"
        end

        private def request_timeout(timeout : Float64?) : Float64
          [timeout, @config.request_timeout.to_f64].compact.min
        end

        private def render_research_payload(prompt : String, *, agent : String?, with sources,
                                            provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)?,
                                            provider_options : Payload) : Payload
          raise ArgumentError.new("Research requires a nonempty prompt") if prompt.empty?

          attachments = Attachment.wrap(sources, config: @config)
          payload = json(agent: agent, input: render_interaction_content(prompt, attachments), background: true,
            stream: false)
          payload["tools"] = JSON::Any.new([] of JSON::Any) unless provider_tools.nil?
          options = render_research_options(provider_options)
          entries = provider_tools || [] of CrystalLLM::Tools::ProviderTools::Entry
          apply_provider_tools(payload, entries).merge(options)
        end

        private def render_research_options(provider_options : Payload) : Payload
          unsupported = provider_options.keys - %w[agent_config service_tier]
          unless unsupported.empty?
            raise ArgumentError.new(
              "Vertex AI research options only support agent_config and service_tier: #{unsupported.join(", ")}")
          end

          provider_options
        end

        private def merge_server_tool_entries(payload : Payload, entries : Array(JSON::Any)) : Nil
          entries.each do |entry|
            fields = entry.as_h?
            next unless fields && Support::JSONValue.string?(fields["type"]?) == "mcp_server"

            unsupported = fields.keys - MCP_OPTIONS
            next if unsupported.empty?

            raise ArgumentError.new("Vertex AI research MCP does not support: #{unsupported.join(", ")}")
          end
          super(payload, entries)
        end

        private def parse_research_job(response : Transport::Response, *, agent : String? = nil,
                                       id : String? = nil) : ResearchJob
          data = response.body
          begin
            state = parse_research_state(response)
            ResearchJob.new(state, id: Support::JSONValue.string?(data["id"]?).to_s, provider: @provider.slug,
              agent: Support::JSONValue.string?(data["agent"]?) || agent, protocol: self)
          rescue error : CrystalLLM::Error | ArgumentError
            fields = data.as_h?
            identifier = id || fields.try { |hash| Support::JSONValue.string?(hash["id"]?) }
            raise error if identifier.nil? || identifier.empty?

            returned_agent = fields.try { |hash| Support::JSONValue.string?(hash["agent"]?) }
            job = ResearchJob.new(id: identifier, provider: @provider.slug, agent: agent || returned_agent,
              protocol: self, status: "pending", raw: data)
            raise ResearchJob::Error.new(
              "Research returned an invalid job response (job #{identifier}): #{error.message}",
              job: job, response: response, cause: error)
          end
        end

        private def parse_research_state(response : Transport::Response) : ResearchJob::State
          data = response.body
          validate_research_response(data, response)
          status = STATUSES[data["status"].as_s]
          message = parse_research_message(data, response) if %w[completed incomplete].includes?(status)
          ResearchJob::State.new(status: status, raw: data, message: message, error: parse_research_error(data),
            tokens: parse_research_tokens(data))
        end

        private def validate_research_response(data : JSON::Any, response : Transport::Response) : Nil
          fields = data.as_h?
          if fields && !Support::JSONValue.string?(fields["id"]?).to_s.empty? &&
             STATUSES.has_key?(fields["status"]?.try(&.as_s?))
            return
          end

          raise CrystalLLM::Error.new("Vertex AI research returned no recognized job state", response: response)
        end

        private def parse_research_tokens(data : JSON::Any) : Tokens
          usage = parse_interaction_usage(data["usage"]? || JSON::Any.new(Payload.new))
          Tokens.new(input: usage[:input_tokens], output: usage[:output_tokens], cache_read: usage[:cache_read_tokens],
            thinking: usage[:thinking_tokens])
        end

        private def parse_research_message(data : JSON::Any, response : Transport::Response) : Message
          status = data["status"].as_s == "completed" ? "completed" : "incomplete"
          state = JSON::Any.new(data.as_h.merge({"status" => JSON::Any.new(status)}))
          tokens = parse_research_tokens(data)
          totals = {} of String => JSON::Any
          tokens.reported_cost.try { |total| totals["total"] = JSON::Any.new(total) }
          cost = Cost.from_h(totals, tokens: tokens)
          parse_completion_body(state, raw: response, model: nil, cost: cost)
        end

        private def parse_research_error(data : JSON::Any) : String?
          errors = (data["errors"]?.try { |list| list.as_a? || [list] } || [] of JSON::Any).compact_map do |error|
            Support::JSONValue.string?(error.as_h?.try(&.["message"]?))
          end
          if error = Support::JSONValue.presence(data["error"]?)
            errors << (error.as_h? ? Support::JSONValue.string?(error["message"]?) : Support::JSONValue.string?(error)).to_s
          end
          errors.join("; ") unless errors.empty?
        end
      end
    end
  end
end
