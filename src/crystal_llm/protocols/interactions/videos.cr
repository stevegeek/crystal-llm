# ported from lib/ruby_llm/protocols/interactions/videos.rb @ ruby_llm 2.2.3
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Gemini Omni video generation. A background interaction is the only way
      # Gemini lets a job be polled, and it requires store: true, so the job
      # stays on Google's servers. Each job is a single turn, not a conversation.
      #
      # Divergences from ruby_llm:
      # - `parse_video_job_status` keeps the seam's signature, which names the
      #   job; `video_job_state(body)` reads the state of an interaction for
      #   it and for `parse_video_job`, which has no job yet.
      # - `download_video` raises Error for a job whose interaction holds no
      #   video, where ruby_llm fails with a NoMethodError.
      #
      # :nodoc:
      module Videos
        private JOB_ID                 = /\A[\w-]+\z/
        private FINISHED_WITHOUT_VIDEO = %w[failed cancelled incomplete budget_exceeded]

        def video_url : String
          "interactions"
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Payload = Payload.new) : Body
          input = attachments.map { |attachment| render_interaction_attachment(attachment) }
          input << json_value({type: "text", text: prompt}) unless prompt.nil? || prompt.empty?
          payload = json(model: model, input: input, background: true, store: true,
            response_format: {type: "video"})

          Support::Utils.deep_merge(payload, provider_options)
        end

        # Gemini refuses uploaded sources in some regions but continues a
        # video it generated everywhere, so a generated Video names its job.
        def render_video_extension_payload(prompt : String?, *, model : String?, extend source : Video | FileSource,
                                           provider_options : Payload = Payload.new) : Body
          raw = source.is_a?(Video) ? source.raw : nil
          unless raw && generated_video(raw)
            return render_video_payload(prompt, model: model, with: [video_extension_attachment(source)],
              provider_options: provider_options)
          end

          payload = render_video_payload(prompt, model: model, provider_options: provider_options).as(Payload)
          payload.merge({"previous_interaction_id" => interaction_field(raw, "id") || JSON::Any.new(nil)})
        end

        def video_request_settings(request : Payload) : Payload
          (request["response_format"]?.try(&.as_h?) || Payload.new).select("duration", "resolution")
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          id = Support::JSONValue.string?(interaction_field(response.body, "id"))
          raise Error.new("Gemini did not return a video generation interaction", response: response) unless id

          state = video_job_state(response.body)
          VideoJob.new(id: id, protocol: self, model: model, duration: duration, resolution: resolution,
            status: state.status, raw: state.raw, error: state.error, tokens: state.tokens)
        end

        def video_job_url(job : VideoJob) : String
          return "interactions/#{job.id}" if job.id.matches?(JOB_ID)

          raise ArgumentError.new("#{job.id.inspect} is not a video interaction id")
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          video_job_state(response.body)
        end

        # The state of the job the interaction *body* describes.
        private def video_job_state(body : JSON::Any) : VideoJob::State
          return VideoJob::State.new(status: "pending", raw: body) unless finished_video_job?(body)

          tokens = parse_video_tokens(body)
          if interaction_status_of(body) == "completed" && generated_video(body)
            return VideoJob::State.new(status: "completed", raw: body, tokens: tokens)
          end

          VideoJob::State.new(status: "failed", raw: body, tokens: tokens, error: video_job_error(body))
        end

        def download_video(job : VideoJob) : Video
          raw = job.raw
          video = raw ? generated_video(raw) : nil
          raise Error.new("Gemini returned no video") unless raw && video

          Video.new(
            data: Base64.decode(Support::JSONValue.string?(interaction_field(video, "data")).to_s),
            mime_type: Support::JSONValue.string?(interaction_field(video, "mime_type")) || "video/mp4",
            model: Support::JSONValue.string?(interaction_field(raw, "model")) || job.model, raw: raw
          )
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
        end

        private def finished_video_job?(body : JSON::Any) : Bool
          status = interaction_status_of(body)
          status == "completed" || (!status.nil? && FINISHED_WITHOUT_VIDEO.includes?(status))
        end

        private def interaction_status_of(body : JSON::Any) : String?
          interaction_field(body, "status").try(&.as_s?)
        end

        private def parse_video_tokens(body : JSON::Any) : Tokens
          usage = parse_interaction_usage(interaction_field(body, "usage"))
          Tokens.new(input: usage[:input_tokens], output: usage[:output_tokens], cache_read: usage[:cache_read_tokens],
            thinking: usage[:thinking_tokens])
        end

        private def video_job_error(body : JSON::Any) : String
          message = interaction_error_messages(body).join("; ")
          message.empty? ? "Gemini returned no video" : message
        end

        private def generated_video(body : JSON::Any) : JSON::Any?
          steps = interaction_field(body, "steps").try(&.as_a?) || [] of JSON::Any
          steps.select { |step| interaction_step_type(step) == "model_output" }
            .flat_map { |step| interaction_field(step, "content").try(&.as_a?) || [] of JSON::Any }
            .find { |part| interaction_step_type(part) == "video" && interaction_field(part, "data") }
        end
      end
    end
  end
end
