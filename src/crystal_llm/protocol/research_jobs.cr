# ported from lib/ruby_llm/protocol/research_jobs.rb @ ruby_llm 2.3.0
require "uri"

module CrystalLLM
  class Protocol
    # The lifecycle of a hosted, single-turn research job: one submission,
    # then polling and cancellation by the job's ID. A protocol including it
    # supplies the job URL, the request payload, its statuses, and how a
    # finished job becomes a Message.
    #
    # Divergences from ruby_llm:
    # - What a submission or a poll reads is a `ResearchJob::State`, where
    #   ruby_llm builds a Hash of the same fields.
    # - The provider tools arrive as the entries `ResearchJob` normalized, or
    #   nil when none were asked for.
    # - `parse_research_tokens` is the seam in place of
    #   `parse_research_usage`, whose Hash ruby_llm renames into Tokens
    #   fields.
    #
    # :nodoc:
    module ResearchJobs
      abstract def research_jobs_url : String
      abstract def research_statuses : Hash(String, String)
      abstract def research_options : Array(String)
      abstract def research_agent(data : JSON::Any) : String?
      abstract def render_research_payload(prompt : String, *, agent : String?, attachments : Array(Attachment),
                                           provider_options : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      abstract def parse_research_tokens(data : JSON::Any) : Tokens
      abstract def parse_research_message(data : JSON::Any, response : Transport::Response,
                                          tokens : Tokens) : Message?

      def create_research_job(prompt : String, *, agent : String?, with sources = nil,
                              provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)? = nil,
                              provider_options : Hash(String, JSON::Any) = {} of String => JSON::Any) : ResearchJob
        raise ArgumentError.new("Research requires a nonempty prompt") if prompt.empty?

        payload = render_research_payload(prompt, agent: agent, attachments: Attachment.wrap(sources, config: @config),
          provider_options: provider_options)
        payload = render_research_tools(payload, provider_tools)
        response = @connection.post(research_url, payload, idempotent: false)
        parse_research_job(response, agent: agent)
      end

      def find_research_job(id : String) : ResearchJob
        response = @connection.get(research_url(id))
        unless research_job?(response.body)
          raise CrystalLLM::Error.new("#{id} is not a research job", response: response)
        end

        parse_research_job(response, id: id)
      end

      def refresh_research_job(job : ResearchJob, *, timeout : Float64? = nil) : ResearchJob::State
        limit = request_timeout(timeout)
        response = @connection.get(research_url(job.id)) do |request|
          request.options.timeout = limit
        end
        parse_research_state(response)
      end

      def cancel_research_job(job : ResearchJob, *, timeout : Float64? = nil) : ResearchJob::State
        limit = request_timeout(timeout)
        response = @connection.post("#{research_url(job.id)}/cancel", {} of String => JSON::Any,
          idempotent: false) do |request|
          request.options.timeout = limit
        end
        parse_research_state(response)
      end

      private def research_url(id : String? = nil) : String
        return research_jobs_url if id.nil?
        raise ArgumentError.new("Research job ID must not be empty") if id.empty?

        "#{research_jobs_url}/#{URI.encode_www_form(id)}"
      end

      private def request_timeout(timeout : Float64?) : Float64
        [timeout, @config.request_timeout.to_f64].compact.min
      end

      private def render_research_tools(payload : Hash(String, JSON::Any),
                                        provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry)?) : Hash(String, JSON::Any)
        payload["tools"] = JSON::Any.new([] of JSON::Any) unless provider_tools.nil?
        apply_provider_tools(payload, provider_tools || [] of CrystalLLM::Tools::ProviderTools::Entry)
      end

      private def render_research_options(provider_options : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        unsupported = provider_options.keys - research_options
        unless unsupported.empty?
          raise ArgumentError.new("Research options only support #{research_options.join(", ")}: " \
                                  "#{unsupported.join(", ")}")
        end

        provider_options
      end

      private def parse_research_job(response : Transport::Response, *, agent : String? = nil,
                                     id : String? = nil) : ResearchJob
        data = response.body
        begin
          state = parse_research_state(response)
          ResearchJob.new(state, id: research_job_id(data).to_s, provider: @provider.slug,
            agent: research_agent(data) || agent, protocol: self)
        rescue error : CrystalLLM::Error | ArgumentError | KeyError | TypeCastError
          identifier = id || (research_job_id(data) if data.as_h?)
          raise error if identifier.nil? || identifier.empty?

          job = ResearchJob.new(id: identifier, provider: @provider.slug,
            agent: agent || (research_agent(data) if data.as_h?), protocol: self, status: "pending", raw: data)
          raise ResearchJob::Error.new(
            "Research returned an invalid job response (job #{identifier}): #{error.message}",
            job: job, response: response, cause: error)
        end
      end

      private def parse_research_state(response : Transport::Response) : ResearchJob::State
        data = response.body
        status = research_statuses[data["status"]?.try(&.as_s?)]? if data.as_h?
        if status.nil? || research_job_id(data).to_s.empty?
          raise CrystalLLM::Error.new("Research returned no recognized job state", response: response)
        end

        tokens = parse_research_tokens(data)
        message = parse_research_message(data, response, tokens) if {"completed", "incomplete"}.includes?(status)
        ResearchJob::State.new(status: status, raw: data, message: message, error: parse_research_error(data),
          tokens: tokens)
      end

      private def research_job_id(data : JSON::Any) : String?
        Support::JSONValue.string?(data["id"]?)
      end

      private def research_job?(data : JSON::Any) : Bool
        !data.as_h?.nil?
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
