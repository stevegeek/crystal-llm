# ported from lib/ruby_llm/providers/openrouter/videos.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # OpenRouter's asynchronous video generation API. Reference images
      # become frame_images entries, and finished videos are downloaded
      # from the job's authenticated content endpoint.
      module Videos
        FRAME_TYPES = %w[first_frame last_frame]

        def video_url : String
          "videos"
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = json(model: model, prompt: prompt)
          payload["frame_images"] = json_value(frame_images(attachments)) unless attachments.empty?

          payload.merge(provider_options)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          body = response.body
          id = Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(body, "id")))
          raise Error.new("OpenRouter did not return a video job", response: response) unless id

          VideoJob.new(id: id, protocol: self, model: model, status: job_status(body), raw: body,
            duration: duration, resolution: resolution)
        end

        def video_request_settings(request : Protocol::Payload) : Protocol::Payload
          json(duration: request["duration"]?, resolution: truthy_value(request["resolution"]?) || request["size"]?)
        end

        def video_job_url(job : VideoJob) : String
          "videos/#{job.id}"
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          body = response.body
          status = job_status(body)
          usage = Support::JSONValue.dig?(body, "usage").try(&.as_h?) || {} of String => JSON::Any
          error = if status == "failed"
                    truthy_value(Support::JSONValue.dig?(body, "error")) || Support::JSONValue.dig?(body, "status")
                  end

          VideoJob::State.new(status: status, raw: body, reported_cost: reported_cost(usage), error: error)
        end

        def download_video(job : VideoJob) : Video
          response = @connection.get "videos/#{job.id}/content?index=0"

          Video.new(
            data: response.body_bytes,
            mime_type: response.headers["content-type"]? || "video/mp4",
            model: job.model,
            raw: job.raw
          )
        end

        private def job_status(body : JSON::Any) : String
          case Support::JSONValue.dig?(body, "status").try(&.as_s?)
          when "completed"                      then "completed"
          when "failed", "cancelled", "expired" then "failed"
          else                                       "pending"
          end
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          if attachments.size > 2
            raise Error.new("OpenRouter video generation takes at most first and last frame images")
          end

          attachments.each do |attachment|
            next if attachment.url?
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?
          end
        end

        private def frame_images(attachments : Array(Attachment)) : Array(Protocol::Payload)
          attachments.map_with_index do |attachment, index|
            json(type: "image_url", image_url: {url: attachment.url_or_data_uri}, frame_type: FRAME_TYPES[index]?)
          end
        end
      end
    end
  end
end
