# ported from lib/ruby_llm/providers/vertexai/videos.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Veo prediction jobs with inline or Cloud Storage video output.
      module Videos
        def video_url : String
          "#{vertexai.model_path(model_id(@model))}:predictLongRunning"
        end

        def video_job_url(job : VideoJob) : String
          "#{video_operation_name(job).split("/operations/").first}:fetchPredictOperation"
        end

        def refresh_video_job(job : VideoJob) : VideoJob::State
          response = @connection.post video_job_url(job), json(operationName: job.id)
          parse_video_job_status(response, job: job)
        end

        def download_video(job : VideoJob) : Video
          video = generated_video(job.raw)
          raise Error.new("Vertex AI returned no video") unless video

          data = if encoded = Support::JSONValue.string?(dig(video, "bytesBase64Encoded"))
                   decode64(encoded)
                 else
                   uri = Support::JSONValue.string?(dig(video, "gcsUri")) ||
                         raise KeyError.new(%(Missing hash key: "gcsUri"))
                   @provider.download_file(uri).to_slice
                 end

          Video.new(data: data, mime_type: Support::JSONValue.string?(dig(video, "mimeType")) || "video/mp4",
            model: job.model, raw: job.raw)
        end

        private def render_video_extension(source : Video | Protocol::FileSource) : Hash(String, JSON::Any)
          uri = source.is_a?(UploadedFile) ? source.uri : source
          return json(gcsUri: uri, mimeType: "video/mp4") if uri.is_a?(String) && uri.starts_with?("gs://")

          video = video_extension_attachment(source)
          json(bytesBase64Encoded: video.encoded, mimeType: video.mime_type)
        end

        private def render_video_image(image : Attachment) : Hash(String, JSON::Any)
          json(bytesBase64Encoded: image.encoded, mimeType: image.mime_type)
        end

        private def generated_video(body : JSON::Any?) : JSON::Any?
          video = dig(body, "response", "videos", 0)
          return unless video

          video if %w[bytesBase64Encoded gcsUri].any? { |key| !Support::JSONValue.string?(dig(video, key)).to_s.empty? }
        end

        private def filtered_video_failure(body : JSON::Any) : VideoJob::State
          error = Support::JSONValue.strings(dig(body, "response", "raiMediaFilteredReasons")).join(' ')
          error = "Vertex AI returned no video" if error.empty?
          VideoJob::State.new(status: "failed", raw: body, error: error)
        end
      end
    end
  end
end
