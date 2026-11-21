# ported from lib/ruby_llm/protocols/elevenlabs/flows/videos.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      class Flows < Protocol
        # :nodoc:
        module Videos
          def video_url : String
            "v1/flows/video"
          end

          def render_video_payload(prompt : String?, *, model : String?,
                                   with attachments : Array(Attachment) = [] of Attachment,
                                   provider_options : Payload = Payload.new) : Body
            payload = if model == "creatify-aurora"
                        render_character_animation(prompt, with: attachments)
                      else
                        render_video_inputs(prompt, with: attachments)
                      end
            Support::Utils.deep_merge(json(model_id: model).merge(payload), provider_options)
          end

          def render_video_inputs(prompt : String?, *, with attachments : Array(Attachment)) : Payload
            payload = compact(json(prompt: prompt))
            if attachments.all?(&.image?)
              raise ArgumentError.new("Video generation accepts at most two frame images") if attachments.size > 2

              attachments[0]?.try { |frame| payload["start_frame"] = JSON::Any.new(render_media_reference(frame)) }
              attachments[1]?.try { |frame| payload["end_frame"] = JSON::Any.new(render_media_reference(frame)) }
            else
              render_video_references(payload, attachments)
            end
            payload
          end

          def render_character_animation(prompt : String?, *, with attachments : Array(Attachment)) : Payload
            unless prompt.nil? || prompt.empty?
              raise ArgumentError.new("Creatify Aurora uses image and audio input; omit the prompt")
            end

            image = attachments.select(&.image?)
            audio = attachments.select(&.audio?)
            unless attachments.size == 2 && image.size == 1 && audio.size == 1
              raise ArgumentError.new("Creatify Aurora requires exactly one image and one audio attachment")
            end

            json(image: render_media_reference(image.first), audio: render_media_reference(audio.first))
          end

          def render_video_references(payload : Payload, attachments : Array(Attachment)) : Nil
            {
              "images" => ->(attachment : Attachment) { attachment.image? },
              "audios" => ->(attachment : Attachment) { attachment.audio? },
              "videos" => ->(attachment : Attachment) { attachment.video? },
            }.each do |field, predicate|
              references = attachments.select { |attachment| predicate.call(attachment) }
              next if references.empty?

              payload[field] = json_value(references.map { |attachment| render_media_reference(attachment) })
            end
          end

          def parse_video_job(response : Transport::Response, *, model : String?,
                              duration : Int64 | Float64 | Nil = nil, resolution : String? = nil) : VideoJob
            body = response.body
            id = Support::JSONValue.dig?(body, "id") || raise KeyError.new(%(Missing hash key: "id"))
            VideoJob.new(id: Support::JSONValue.string?(id).to_s, protocol: self, model: model, raw: body,
              duration: duration, resolution: resolution)
          end

          def video_request_settings(request : Payload) : Payload
            json(duration: request["duration_secs"]?, resolution: request["resolution"]?)
          end

          def video_job_url(job : VideoJob) : String
            "#{video_url}/#{job.id}"
          end

          def parse_video_job_status(response : Transport::Response, *, job : VideoJob) : VideoJob::State
            parse_generation_status(response.body)
          end

          def download_video(job : VideoJob) : Video
            raw = job.raw
            Video.new(url: Support::JSONValue.string?(video_fetch(raw, "content_url")),
              mime_type: Support::JSONValue.string?(video_fetch(raw, "content_mime_type")), model: job.model, raw: raw)
          end

          private def validate_animate_inputs!(*, with attachments : Array(Attachment)) : Nil
            attachments.each do |attachment|
              unless attachment.image? || attachment.audio? || attachment.video?
                raise UnsupportedAttachmentError.new(attachment.mime_type)
              end
            end
          end

          # Ruby's `Hash#fetch`.
          private def video_fetch(data : JSON::Any?, key : String) : JSON::Any
            Support::JSONValue.dig?(data, key) || raise KeyError.new(%(Missing hash key: "#{key}"))
          end
        end
      end
    end
  end
end
