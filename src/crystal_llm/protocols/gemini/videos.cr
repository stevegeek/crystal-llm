# ported from lib/ruby_llm/protocols/gemini/videos.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Veo video generation through the Gemini API's long-running predict
      # operations. The finished video is a Files API URI that requires the
      # API key to download.
      module Videos
        private OPERATION_NAME = /\A(?:[\w-][\w.-]*\/)*operations\/[\w-][\w.-]*\z/

        def video_url : String
          "models/#{model_id(@model)}:predictLongRunning"
        end

        def render_video_payload(prompt : String?, *, model : String?,
                                 with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Payload = Payload.new) : Body
          instance = json(prompt: prompt)
          attachments.first?.try { |image| instance["image"] = JSON::Any.new(render_video_image(image)) }
          Support::Utils.deep_merge(json(instances: [instance]), provider_options)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          name = Support::JSONValue.string?(truthy_value(dig(response.body, "name")))
          raise Error.new("Gemini did not return a video generation operation", response: response) unless name

          VideoJob.new(id: name, protocol: self, model: model, raw: response.body, duration: duration,
            resolution: resolution)
        end

        def video_request_settings(request : Payload) : Payload
          parameters = truthy_value(request["parameters"]?)
          json(duration: dig(parameters, "durationSeconds"), resolution: dig(parameters, "resolution"))
        end

        def render_video_extension_payload(prompt : String?, *, model : String?, extend source : Video | FileSource,
                                           provider_options : Payload = Payload.new) : Body
          video = render_video_extension(source)
          Support::Utils.deep_merge(json(instances: [{prompt: prompt, video: video}]), provider_options)
        end

        def video_job_url(job : VideoJob) : String
          video_operation_name(job)
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          body = response.body
          if truthy_value(dig(body, "error"))
            VideoJob::State.new(status: "failed", raw: body,
              error: dig(body, "error", "message"))
          elsif truthy_value(dig(body, "done"))
            generated_video(body) ? VideoJob::State.new(status: "completed", raw: body) : filtered_video_failure(body)
          else
            VideoJob::State.new(status: "pending", raw: body)
          end
        end

        # The file URI answers with a redirect to the download host, and
        # both hops require the API key.
        def download_video(job : VideoJob) : Video
          video = generated_video(job.raw)
          response = @connection.get(Support::JSONValue.string?(dig(video, "uri")).to_s, raw: true)
          if response.status // 100 == 3
            response = @connection.get(response.headers["location"], raw: true)
          end

          Video.new(
            data: response.body_bytes,
            mime_type: Support::JSONValue.string?(truthy_value(dig(video, "mimeType"))) || "video/mp4",
            model: job.model,
            raw: job.raw
          )
        end

        # The name is the URL, so a job id from outside must not be able to
        # send the API key to another host.
        private def video_operation_name(job : VideoJob) : String
          return job.id if job.id.matches?(OPERATION_NAME)

          raise ArgumentError.new("#{job.id.inspect} is not a video operation name")
        end

        private def render_video_extension(source : Video | FileSource) : Hash(String, JSON::Any)
          if source.is_a?(Video) && (raw = source.raw)
            uri = Support::JSONValue.string?(truthy_value(dig(generated_video(raw), "uri")))
            return json(uri: uri) if uri
          end

          video = video_extension_attachment(source)
          return json(uri: video.source.to_s) if video.url?
          return json(uri: video.provider_file_uri) if video.provider_file?

          raise ArgumentError.new("Gemini extends generated Veo videos; pass the returned Video or its URI")
        end

        private def render_video_image(image : Attachment) : Hash(String, JSON::Any)
          json(inlineData: {mimeType: image.mime_type, data: image.encoded})
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          raise Error.new("Veo takes a single reference image") if attachments.size > 1

          attachments.each do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?
          end
        end

        private def generated_video(body : JSON::Any?) : JSON::Any?
          truthy_value(dig(body, "response", "generateVideoResponse", "generatedSamples", 0, "video"))
        end

        private def filtered_video_failure(body : JSON::Any) : VideoJob::State
          reasons = dig(body, "response", "generateVideoResponse", "raiMediaFilteredReasons")
          error = (reasons.try(&.as_a?) || [reasons].compact).join(' ') { |reason| reason.as_s? || reason.to_json }
          error = "Gemini returned no video" if error.empty?
          VideoJob::State.new(status: "failed", raw: body, error: error)
        end
      end
    end
  end
end
