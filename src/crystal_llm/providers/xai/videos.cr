# ported from lib/ruby_llm/providers/xai/videos.rb @ ruby_llm 2.2.3
require "json"
require "./reported_cost"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Grok Imagine generation, editing, and extension jobs.
      module Videos
        include Providers::XAI::ReportedCost

        def video_url : String
          "videos/generations"
        end

        def video_request_url(payload : Protocol::Body) : String
          payload.has_key?("video") ? "videos/edits" : video_url
        end

        def video_extension_url : String
          "videos/extensions"
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = json(model: model, prompt: prompt)
          if attachment = attachments.first?
            key = attachment.video? ? "video" : "image"
            payload[key] = JSON::Any.new(video_reference(attachment))
          end

          payload.merge(provider_options)
        end

        def render_video_extension_payload(prompt : String?, *, model : String?,
                                           extend source : Video | Protocol::FileSource,
                                           provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          video = video_extension_attachment(source)
          json(model: model, prompt: prompt, video: video_reference(video)).merge(provider_options)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          body = response.body
          id = Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(body, "request_id")))
          raise Error.new("xAI did not return a video request id", response: response) unless id

          VideoJob.new(id: id, protocol: self, model: model, raw: body, duration: duration, resolution: resolution)
        end

        def video_job_url(job : VideoJob) : String
          "videos/#{job.id}"
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          body = response.body
          usage = Support::JSONValue.dig?(body, "usage").try(&.as_h?) || Protocol::Payload.new
          reported = reported_cost(usage)

          case status = Support::JSONValue.dig?(body, "status").try(&.as_s?)
          when "done"
            VideoJob::State.new(status: "completed", raw: body, reported_cost: reported)
          when "failed", "expired"
            VideoJob::State.new(status: "failed", raw: body, reported_cost: reported,
              error: truthy_value(Support::JSONValue.dig?(body, "error")) || status)
          else
            VideoJob::State.new(status: "pending", raw: body, reported_cost: reported)
          end
        end

        def download_video(job : VideoJob) : Video
          video = Support::JSONValue.dig?(job.raw, "video")

          Video.new(
            url: Support::JSONValue.string?(Support::JSONValue.dig?(video, "url")),
            mime_type: "video/mp4",
            duration: Support::JSONValue.float?(Support::JSONValue.dig?(video, "duration")),
            model: Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(job.raw, "model"))) || job.model,
            raw: job.raw
          )
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          if attachments.size > 1
            raise Error.new("xAI video generation takes a single reference image or video")
          end

          attachments.each do |attachment|
            next if attachment.provider_file? || attachment.url?
            unless attachment.image? || attachment.video?
              raise UnsupportedAttachmentError.new(attachment.mime_type)
            end
          end
        end

        private def video_reference(attachment : Attachment) : Protocol::Payload
          return json(file_id: attachment.provider_file_id) if attachment.provider_file?

          json(url: attachment.url_or_data_uri)
        end
      end
    end
  end
end
