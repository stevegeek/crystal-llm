# ported from lib/ruby_llm/providers/zai/videos.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class ZAI < Provider
      # CogVideoX jobs. Reference images are the first frame, or the first
      # and last frames, as URLs or data URIs. Job states come from the
      # async-result endpoint, and finished videos are hosted by Z.ai.
      module Videos
        private MAX_VIDEO_IMAGES = 2

        def video_url : String
          "videos/generations"
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = compact(json(model: model, prompt: prompt))
          payload["image_url"] = json_value(attachments.map(&.url_or_data_uri)) unless attachments.empty?
          payload.merge(provider_options)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          id = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "id"))
          raise Error.new("Z.ai did not return a video job id", response: response) unless id

          VideoJob.new(id: id, protocol: self, model: model, raw: response.body, duration: duration,
            resolution: resolution)
        end

        def video_request_settings(request : Protocol::Payload) : Protocol::Payload
          compact(json(duration: request["duration"]?, resolution: request["size"]?))
        end

        def video_job_url(job : VideoJob) : String
          "async-result/#{job.id}"
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          body = response.body
          case Support::JSONValue.string?(Support::JSONValue.dig?(body, "task_status"))
          when "SUCCESS" then VideoJob::State.new(status: "completed", raw: body)
          when "FAIL"    then VideoJob::State.new(status: "failed", raw: body, error: "Z.ai could not generate the video")
          else                VideoJob::State.new(status: "pending", raw: body)
          end
        end

        def download_video(job : VideoJob) : Video
          raw = job.raw
          url = Support::JSONValue.string?(Support::JSONValue.dig?(raw, "video_result", 0, "url"))
          raise Error.new("Z.ai video job has no video") unless url

          Video.new(url: url, mime_type: "video/mp4",
            model: Support::JSONValue.string?(Support::JSONValue.dig?(raw, "model")) || job.model, raw: raw)
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          raise Error.new("Z.ai takes at most a first and a last frame") if attachments.size > MAX_VIDEO_IMAGES

          attachments.each do |attachment|
            next if attachment.url?
            if attachment.provider_file? || !attachment.image?
              raise UnsupportedAttachmentError.new(attachment.mime_type)
            end
          end
        end
      end
    end
  end
end
