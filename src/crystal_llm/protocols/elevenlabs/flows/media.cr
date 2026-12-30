# ported from lib/ruby_llm/protocols/elevenlabs/flows/media.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      class Flows < Protocol
        # :nodoc:
        module Media
          def render_media_reference(attachment : Attachment) : Payload
            unless attachment.image? || attachment.audio? || attachment.video?
              raise UnsupportedAttachmentError.new(attachment.mime_type)
            end

            if attachment.provider_file?
              unless attachment.source.as(UploadedFile).provider.to_s == @provider.slug
                raise ArgumentError.new("ElevenLabs media references require an asset from the same provider")
              end

              json(type: "asset", asset_id: attachment.provider_file_id)
            else
              json(type: "inline_base64", content_base64: attachment.encoded, mime_type: attachment.mime_type)
            end
          end

          def parse_generation_status(body : JSON::Any) : VideoJob::State
            status = Support::JSONValue.dig?(body, "status")
            case status.try(&.as_s?)
            when "pending", "generating"
              VideoJob::State.new(status: "pending", raw: body)
            when "completed"
              unless Support::JSONValue.truthy?(Support::JSONValue.dig?(body, "content_url"))
                raise Error.new("ElevenLabs completed a generation without an output URL")
              end

              VideoJob::State.new(status: "completed", raw: body)
            when "failed"
              error = Support::JSONValue.dig?(body, "error_message")
              error = Support::JSONValue.dig?(body, "failure_reason") unless Support::JSONValue.truthy?(error)
              VideoJob::State.new(status: "failed", raw: body, error: Support::JSONValue.string?(error))
            else
              raise Error.new("ElevenLabs returned an unknown generation status: #{status.try(&.raw).inspect}")
            end
          end
        end
      end
    end
  end
end
