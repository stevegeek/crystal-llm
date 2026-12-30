# ported from lib/ruby_llm/protocols/bedrock/async_videos.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "uuid"

module CrystalLLM
  module Protocols
    module Bedrock
      # Luma Ray 2 video generation through Bedrock asynchronous invocation.
      class AsyncVideos < Protocol
        def video_url : String
          "/async-invoke"
        end

        def render_video_payload(prompt : String?, *, model : String?, with attachments : Array(Attachment) = [] of Attachment,
                                 provider_options : Payload = Payload.new) : Body
          output_uri = video_output_uri
          outer = provider_options.select("clientRequestToken", "tags")
          input = json(prompt: prompt).merge(render_keyframes(attachments)).merge(provider_options.reject(outer.keys))
          json(modelId: model, modelInput: input, clientRequestToken: UUID.random.to_s,
            outputDataConfig: {s3OutputDataConfig: {s3Uri: output_uri}}).merge(outer)
        end

        def post_video(url : String, payload : Body) : Transport::Response
          @connection.post(url, payload.as(Payload).to_json, idempotent: false)
        end

        def parse_video_job(response : Transport::Response, *, model : String?,
                            duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
          id = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "invocationArn"))
          raise Error.new("Bedrock did not return a video invocation ARN", response: response) unless id

          VideoJob.new(id: id, protocol: self, model: model, raw: response.body, duration: duration,
            resolution: resolution)
        end

        def video_request_settings(request : Payload) : Payload
          super(request["modelInput"]?.try(&.as_h?) || Payload.new)
        end

        def video_job_url(job : VideoJob) : String
          "/async-invoke/#{URI.encode_www_form(job.id)}"
        end

        def refresh_video_job(job : VideoJob) : VideoJob::State
          url = video_job_url(job)
          parse_video_job_status(@connection.get(url), job: job)
        end

        def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
          body = response.body
          raw_status = Support::JSONValue.dig?(body, "status")
          status = case Support::JSONValue.string?(raw_status)
                   when "InProgress" then "pending"
                   when "Completed"  then "completed"
                   when "Failed"     then "failed"
                   else
                     shown = raw_status.nil? || raw_status.raw.nil? ? "nil" : raw_status.to_json
                     raise Error.new("Unknown Bedrock video status: #{shown}", response: response)
                   end
          VideoJob::State.new(status: status, raw: body,
            error: Support::JSONValue.string?(Support::JSONValue.dig?(body, "failureMessage")))
        end

        def download_video(job : VideoJob) : Video
          prefix = Support::JSONValue.string?(Support::JSONValue.dig?(job.raw, "outputDataConfig", "s3OutputDataConfig", "s3Uri"))
          raise Error.new("Bedrock video job has no output S3 URI") unless prefix

          prefix_length = (prefix.rindex(/[^\/]/) || -1) + 1
          uris = @provider.list_file_uris("#{prefix[0, prefix_length]}/")
          videos = uris.select(&.downcase.ends_with?(".mp4"))
          raise Error.new("Expected exactly one MP4 in the Bedrock video output") unless videos.size == 1

          Video.new(data: @provider.download_file(videos.first), mime_type: "video/mp4", model: job.model, raw: job.raw)
        end

        private def video_output_uri : String
          uri = @config.bedrock_video_s3_uri
          unless uri && uri.matches?(/\As3:\/\/[a-z0-9][.\-a-z0-9]{1,61}[a-z0-9]\/[^?#]+\z/)
            raise ConfigurationError.new("Set bedrock_video_s3_uri to the intended s3://bucket/output-prefix")
          end

          uri
        end

        private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
          raise ArgumentError.new("Luma Ray 2 accepts at most two reference images") if attachments.size > 2

          attachments.each do |attachment|
            if attachment.provider_file?
              raise ArgumentError.new("Luma Ray 2 requires image bytes or URLs, not uploaded file ids")
            end

            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?
          end
        end

        private def render_keyframes(attachments : Array(Attachment)) : Payload
          return Payload.new if attachments.empty?

          frames = Payload.new
          attachments.each_with_index do |attachment, index|
            frames["frame#{index}"] = json_value({type: "image", source: {type: "base64", media_type: attachment.mime_type,
                                                                          data: attachment.encoded}})
          end
          json(keyframes: frames)
        end
      end
    end
  end
end
