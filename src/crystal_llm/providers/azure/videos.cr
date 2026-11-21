# ported from lib/ruby_llm/providers/azure/videos.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Sora video generation jobs on Azure OpenAI. The API lives under
      # the resource's /openai/v1 base and is versioned 'preview' while
      # Sora is in preview.
      module Videos
        API_VERSION = "preview"

        def video_url : String
          azure_video_url("video/generations/jobs")
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          json(model: model, prompt: prompt).merge(provider_options)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          id = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "id"))
          raise Error.new("Azure did not return a video generation job", response: response) unless id

          VideoJob.new(id: id, protocol: self, model: model, raw: response.body, duration: duration,
            resolution: resolution)
        end

        def video_request_settings(request : Protocol::Payload) : Protocol::Payload
          width = Support::JSONValue.presence(request["width"]?)
          height = Support::JSONValue.presence(request["height"]?)
          resolution = width && height ? "#{Support::JSONValue.string?(width)}x#{Support::JSONValue.string?(height)}" : nil
          json(duration: request["n_seconds"]?, resolution: resolution)
        end

        def video_job_url(job : VideoJob) : String
          azure_video_url("video/generations/jobs/#{job.id}")
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          body = response.body
          status = Support::JSONValue.string?(Support::JSONValue.dig?(body, "status"))
          case status
          when "succeeded"
            VideoJob::State.new(status: "completed", raw: body)
          when "failed", "cancelled"
            VideoJob::State.new(status: "failed", raw: body,
              error: Support::JSONValue.dig?(body, "failure_reason") || status)
          else
            VideoJob::State.new(status: "pending", raw: body)
          end
        end

        def download_video(job : VideoJob) : Video
          generation_id = Support::JSONValue.string?(Support::JSONValue.dig?(job.raw, "generations", 0, "id"))
          raise Error.new("Azure video job has no generations") unless generation_id

          response = @connection.get(azure_video_url("video/generations/#{generation_id}/content/video"), raw: true)

          Video.new(
            data: response.body_bytes,
            mime_type: response.headers["content-type"]? || "video/mp4",
            model: Support::JSONValue.string?(Support::JSONValue.dig?(job.raw, "model")) || job.model,
            duration: Support::JSONValue.float?(Support::JSONValue.dig?(job.raw, "n_seconds")),
            raw: job.raw
          )
        end

        private def azure_video_url(path : String) : String
          "#{@provider.as(Providers::Azure).azure_openai_v1_base}/#{path}?api-version=#{API_VERSION}"
        end
      end
    end
  end
end
