# ported from lib/ruby_llm/protocols/gpustack/videos.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module GPUStack
      # vLLM-Omni video jobs through GPUStack's model proxy.
      module Videos
        def video_url : String
          "#{@provider.as(Providers::GPUStack).backend_api_base}/v1/videos"
        end

        # The payload is a JSON object whose values are form fields: the
        # request's Content-Type makes the transport send it as a form.
        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          options = video_options(provider_options)
          payload = compact(json(model: model, prompt: prompt).merge(video_references(attachments)).merge(options))
          payload.transform_values do |value|
            value.as_h? || value.as_a? ? JSON::Any.new(value.to_json) : value
          end
        end

        def post_video(url : String, payload : Protocol::Body) : Transport::Response
          @connection.post(url, payload, idempotent: false) do |request|
            request.headers["Content-Type"] = "multipart/form-data"
          end
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          body = response.body
          id = Support::JSONValue.string?(Support::JSONValue.dig?(body, "id"))
          raise Error.new("GPUStack did not return a video job id", response: response) unless id

          state = video_job_state(body)
          VideoJob.new(id: id, protocol: self, model: Support::JSONValue.string?(body["model"]?) || model,
            status: state.status, raw: state.raw, error: state.error, duration: duration, resolution: resolution)
        end

        def video_request_settings(request : Protocol::Payload) : Protocol::Payload
          compact(json(duration: request["seconds"]?, resolution: request["size"]?))
        end

        def video_job_url(job : VideoJob) : String
          "#{video_url}/#{job.id}"
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          video_job_state(response.body)
        end

        def download_video(job : VideoJob) : Video
          response = @connection.get("#{video_job_url(job)}/content")
          mime_type = response.headers["content-type"]? ||
                      Support::JSONValue.string?(Support::JSONValue.dig?(job.raw, "media_type"))
          Video.new(data: response.body_bytes, mime_type: mime_type, model: job.model, raw: job.raw)
        end

        private def video_options(options : Protocol::Payload) : Protocol::Payload
          outputs = Support::JSONValue.presence(options["num_outputs_per_prompt"]?)
          if outputs && outputs.raw != 1_i64
            raise ArgumentError.new("animate returns one video; num_outputs_per_prompt must be 1")
          end

          options
        end

        private def video_references(attachments : Array(Attachment)) : Protocol::Payload
          references = Protocol::Payload.new
          attachments.group_by(&.type).each do |type, group|
            values = group.map { |attachment| JSON::Any.new({"#{type}_url" => JSON::Any.new(attachment.for_llm)}) }
            references["#{type}_reference"] = values.size == 1 ? values.first : JSON::Any.new(values)
          end
          references
        end

        private def video_job_state(body : JSON::Any) : VideoJob::State
          wire_status = Support::JSONValue.dig?(body, "status")
          status = case wire_status.try(&.as_s?)
                   when "queued", "in_progress" then "pending"
                   when "completed"             then "completed"
                   when "failed"                then "failed"
                   else
                     raise Error.new("Unknown GPUStack video status: #{wire_status.try(&.raw).inspect}")
                   end
          VideoJob::State.new(status: status, raw: body,
            error: Support::JSONValue.string?(Support::JSONValue.dig?(body, "error", "message")))
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          @provider.as(Providers::GPUStack).backend_api_base
          attachments.each do |attachment|
            if attachment.provider_file?
              raise ArgumentError.new(
                "vLLM-Omni video references require media bytes or URLs, not uploaded file ids")
            end
            next if attachment.image? || attachment.video? || attachment.audio?

            raise UnsupportedAttachmentError.new(attachment.mime_type)
          end
        end
      end
    end
  end
end
