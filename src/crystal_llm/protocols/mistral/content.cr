# ported from lib/ruby_llm/protocols/mistral/content.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    module Mistral
      # Reads the content of Conversations outputs, which the default chat
      # API also returns for a turn that ran hosted tools.
      #
      # Divergence from ruby_llm: what a turn's content parses into is a
      # `Content::Parsed` (ruby_llm: a Hash with the keys `text`, `thinking`,
      # `attachments`, and `citations`).
      #
      # :nodoc:
      module Content
        # The text, thinking, attachments, and citations of a turn.
        class Parsed
          getter text : String::Builder = String::Builder.new
          getter thinking : String::Builder = String::Builder.new
          getter attachments : Array(Attachment) = [] of Attachment
          getter citations : Array(Citation) = [] of Citation

          # The number of characters of text read so far.
          getter text_size : Int32 = 0

          def add_text(text : String) : Nil
            @text << text
            @text_size += text.size
          end

          def content : String
            @text.to_s
          end

          # The thinking read, or nil when there was none.
          def thinking_text : String?
            text = @thinking.to_s
            text.empty? ? nil : text
          end
        end

        private def parse_conversation_content(output : Array(JSON::Any)) : Parsed
          result = Parsed.new
          output.each do |entry|
            next unless conversation_field(entry, "type") == "message.output"

            parse_conversation_parts(Support::JSONValue.dig?(entry, "content"), result)
          end
          output.each do |entry|
            next unless conversation_field(entry, "type") == "tool.execution" &&
                        conversation_field(entry, "name") == "image_generation"

            parse_generated_image(Support::JSONValue.dig?(entry, "info", "result")).try do |image|
              result.attachments << image
            end
          end
          result.attachments.uniq!(&.source)
          result
        end

        private def parse_generated_image(result : JSON::Any?) : Attachment?
          return unless result && Support::JSONValue.truthy?(result)

          url = Support::JSONValue.dig?(JSON.parse(result.as_s), "url").try(&.as_s?)
          Attachment.new(url, config: @config) if url
        end

        private def parse_conversation_parts(content : JSON::Any?, result : Parsed) : Nil
          return if content.nil?
          if text = content.as_s?
            result.add_text(text)
            return
          end

          conversation_list(content).each do |part|
            next if part.raw.nil?

            case conversation_field(part, "type")
            when "text"
              result.add_text(conversation_text(Support::JSONValue.dig?(part, "text")))
            when "thinking"
              conversation_list(Support::JSONValue.dig?(part, "thinking")).each do |item|
                Support::JSONValue.dig?(item, "text").try { |value| result.thinking << conversation_text(value) }
              end
            when "tool_reference"
              result.citations << parse_conversation_citation(part, result.text_size)
            when "tool_file"
              result.attachments << parse_conversation_file(part)
            when "image_url"
              image_url = Support::JSONValue.dig?(part, "image_url")
              url = image_url.try(&.as_h?) ? Support::JSONValue.dig?(image_url, "url") : image_url
              result.attachments << Attachment.new(url.not_nil!.as_s, config: @config)
            end
          end
        end

        private def parse_conversation_citation(part : JSON::Any, offset : Int32) : Citation
          Citation.new(
            url: Support::JSONValue.string?(Support::JSONValue.dig?(part, "url")),
            title: Support::JSONValue.string?(Support::JSONValue.dig?(part, "title")),
            cited_text: Support::JSONValue.string?(Support::JSONValue.dig?(part, "description")),
            start_index: offset, end_index: offset)
        end

        private def parse_conversation_file(part : JSON::Any) : Attachment
          fields = part.as_h
          format = conversation_text(fields["file_type"]?)
          mime_type = format.includes?('/') ? format : CrystalLLM::Files::MimeType.for(name: "file.#{format}")
          file = UploadedFile.new(id: fields["file_id"].as_s, provider: @provider.slug,
            filename: Support::JSONValue.string?(fields["file_name"]?), mime_type: mime_type, downloadable: true,
            metadata: fields)
          Attachment.new(file, config: @config)
        end

        private def conversation_field(entry : JSON::Any, name : String) : String?
          Support::JSONValue.dig?(entry, name).try(&.as_s?)
        end

        # Ruby's `Array(value)` over wire data.
        private def conversation_list(value : JSON::Any?) : Array(JSON::Any)
          return [] of JSON::Any if value.nil? || value.raw.nil?

          value.as_a? || [value]
        end

        # Ruby's `to_s` of a parsed JSON value.
        private def conversation_text(value : JSON::Any?) : String
          return "" if value.nil? || value.raw.nil?

          value.as_s? || value.to_json
        end
      end
    end
  end
end
