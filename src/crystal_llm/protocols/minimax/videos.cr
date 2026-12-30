# ported from lib/ruby_llm/protocols/minimax/videos.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class MiniMax < Protocol
      # Asynchronous video generation on v2/video_generation. The endpoint
      # requires a resolution and duration, and a ratio for text-only
      # requests, so those are defaulted to values every MiniMax-H3 variant
      # takes. A single image is the first frame; other attachments are
      # references.
      module Videos
        DEFAULT_SETTINGS   = {"resolution" => JSON::Any.new("768P"), "duration" => JSON::Any.new(5_i64)}
        DEFAULT_RATIO      = "16:9"
        UNTYPED_MIME_TYPES = [nil, "application/octet-stream"]
        REFERENCE_KINDS    = {"image" => "image_url", "video" => "video_url", "audio" => "audio_url"}

        def video_url : String
          media_url("v2/video_generation")
        end

        def video_job_url(job : VideoJob) : String
          media_url("v2/query/video_generation/#{job.id}")
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Payload = Payload.new) : Body
          content = [json_value({type: "text", text: prompt})] + video_references(attachments)
          payload = json(model: model, content: content)
          payload.merge!(DEFAULT_SETTINGS)
          payload["ratio"] = JSON::Any.new(DEFAULT_RATIO) if attachments.empty?
          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          id = Support::JSONValue.presence(Support::JSONValue.dig?(response.body, "task_id"))
          raise Error.new("MiniMax did not return a video task id", response: response) unless id

          VideoJob.new(id: id.as_s? || id.to_s, protocol: self, model: model, raw: response.body,
            duration: duration, resolution: resolution)
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          parse_video_job_status(response)
        end

        # :nodoc:
        def parse_video_job_status(response : Transport::Response) : VideoJob::State
          task = Support::JSONValue.dig?(response.body, "task").try(&.as_h?)
          raise Error.new("MiniMax did not return a video task", response: response) unless task

          case status = Support::JSONValue.string?(task["status"]?)
          when "succeeded"
            VideoJob::State.new(status: "completed", raw: response.body)
          when "failed", "cancelled"
            error = Support::JSONValue.string?(Support::JSONValue.dig?(task, "error", "message")) || status
            VideoJob::State.new(status: "failed", error: error, raw: response.body)
          else
            VideoJob::State.new(status: "pending", raw: response.body)
          end
        end

        def download_video(job : VideoJob) : Video
          task = Support::JSONValue.dig?(job.raw, "task").try(&.as_h?) || {} of String => JSON::Any
          Video.new(url: Support::JSONValue.string?(Support::JSONValue.dig?(task, "content", "url")),
            mime_type: "video/mp4", duration: Support::JSONValue.float?(task["duration"]?),
            model: Support::JSONValue.string?(task["model"]?) || job.model, raw: job.raw)
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          attachments.each do |attachment|
            next if reference_kind(attachment) || UNTYPED_MIME_TYPES.includes?(attachment.mime_type)

            raise UnsupportedAttachmentError.new(attachment.mime_type)
          end
        end

        private def video_references(attachments : Array(Attachment)) : Array(JSON::Any)
          first_frame = attachments.size == 1 && reference_kind_or_image(attachments.first) == "image"
          attachments.map do |attachment|
            kind = reference_kind_or_image(attachment)
            part = REFERENCE_KINDS[kind]
            JSON::Any.new({
              "type" => JSON::Any.new(part),
              part   => json_value({url: video_reference_url(attachment)}),
              "role" => JSON::Any.new(first_frame ? "first_frame" : "reference_#{kind}"),
            })
          end
        end

        private def reference_kind(attachment : Attachment) : String?
          return "image" if attachment.image?
          return "video" if attachment.video?
          "audio" if attachment.audio?
        end

        private def reference_kind_or_image(attachment : Attachment) : String
          reference_kind(attachment) || "image"
        end

        private def video_reference_url(attachment : Attachment) : String
          return "mm_file://#{attachment.provider_file_id}" if attachment.provider_file?

          attachment.url_or_data_uri
        end
      end
    end
  end
end
