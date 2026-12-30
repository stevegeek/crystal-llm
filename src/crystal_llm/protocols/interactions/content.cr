# ported from lib/ruby_llm/protocols/interactions/content.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "../gemini/media"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Content methods of the Gemini Interactions API.
      #
      # Divergences from ruby_llm:
      # - `interaction_attachment_type` and `interaction_attachment_source`,
      #   which ruby_llm also calls on the module, are class methods here; the
      #   instance methods of the same names delegate to them.
      # - `parse_interaction_content` returns a `ParsedContent` NamedTuple.
      #
      # :nodoc:
      module Content
        CITATION_TYPES = %w[url_citation file_citation place_citation]

        # The text, files, and citations of the output steps of an interaction.
        alias ParsedContent = NamedTuple(text: String, attachments: Array(Attachment), citations: Array(Citation))

        private def render_interaction_content(text : String?, attachments : Array(Attachment)) : Array(JSON::Any)
          parts = [] of JSON::Any
          parts << json_value({type: "text", text: text}) unless text.nil? || text.empty?
          attachments.each { |attachment| parts << render_interaction_attachment(attachment) }
          parts
        end

        def supported_attachment?(attachment : Attachment) : Bool
          (attachment.text? && !attachment.provider_file?) || !interaction_attachment_type(attachment).nil?
        end

        private def render_interaction_attachment(attachment : Attachment) : JSON::Any
          unless supported_attachment?(attachment)
            raise ArgumentError.new("Gemini Interactions does not support #{attachment.mime_type} input")
          end

          if attachment.text? && !attachment.provider_file?
            return json_value({type: "text", text: attachment.content})
          end

          part = json(type: interaction_attachment_type(attachment), mime_type: attachment.mime_type)
          processing = attachment.processing
          part["processing"] = JSON::Any.new(processing) if processing && attachment.video?
          JSON::Any.new(part.merge(interaction_attachment_source(attachment)))
        end

        # Where the bytes of *attachment* are: an uploaded file's URI, a URL,
        # or the bytes themselves.
        def self.interaction_attachment_source(attachment : Attachment) : Hash(String, JSON::Any)
          return {"uri" => JSON::Any.new(attachment.provider_file_uri)} if attachment.provider_file?
          return {"uri" => JSON::Any.new(attachment.source.to_s)} if attachment.url?

          {"data" => JSON::Any.new(attachment.encoded)}
        end

        # :ditto:
        private def interaction_attachment_source(attachment : Attachment) : Hash(String, JSON::Any)
          Content.interaction_attachment_source(attachment)
        end

        # The type of the content part that carries *attachment*, or nil when
        # the API has none for it.
        def self.interaction_attachment_type(attachment : Attachment) : String?
          return "image" if attachment.image?
          return "audio" if attachment.audio?
          return "video" if attachment.video?

          "document" if attachment.pdf? || (attachment.provider_file? && attachment.mime_type == "text/csv")
        end

        # :ditto:
        private def interaction_attachment_type(attachment : Attachment) : String?
          Content.interaction_attachment_type(attachment)
        end

        private def parse_interaction_content(steps : Array(JSON::Any)) : ParsedContent
          text = String::Builder.new
          size = 0
          attachments = [] of Attachment
          citations = [] of Citation
          steps.each do |step|
            next unless interaction_step_type(step) == "model_output"

            (interaction_field(step, "content").try(&.as_a?) || [] of JSON::Any).each do |part|
              if interaction_step_type(part) == "text"
                part_text = Support::JSONValue.string?(interaction_field(part, "text")).to_s
                citations.concat(parse_interaction_citations(part, size))
                text << part_text
                size += part_text.size
              elsif interaction_field(part, "data") || interaction_field(part, "uri")
                attachments << parse_interaction_attachment(part, attachments.size)
              end
            end
          end
          {text: text.to_s, attachments: attachments, citations: citations}
        end

        private def parse_interaction_attachment(part : JSON::Any, index : Int32) : Attachment
          mime_type = Support::JSONValue.string?(interaction_field(part, "mime_type"))
          filename = mime_type ? Gemini::Media.attachment_filename(mime_type, index) : nil
          if uri = Support::JSONValue.string?(interaction_field(part, "uri"))
            Attachment.new(uri, filename: filename, config: @config)
          else
            data = Base64.decode(Support::JSONValue.string?(interaction_field(part, "data")).to_s)
            Attachment.new(IO::Memory.new(data), filename: filename, config: @config)
          end
        end

        # *offset* is the number of characters of answer text before *part*.
        private def parse_interaction_citations(part : JSON::Any, offset : Int32) : Array(Citation)
          text = Support::JSONValue.string?(interaction_field(part, "text")).to_s
          (interaction_field(part, "annotations").try(&.as_a?) || [] of JSON::Any).compact_map do |entry|
            next unless CITATION_TYPES.includes?(interaction_step_type(entry))

            Citation.new(**interaction_citation_source(entry), **interaction_citation_span(text, entry, offset))
          end
        end

        private def interaction_citation_source(entry : JSON::Any)
          page = citation_integer(entry, "page_number")
          {
            url:        citation_string(entry, "url", "document_uri"),
            title:      citation_string(entry, "title", "file_name", "name"),
            source_id:  citation_string(entry, "media_id", "place_id"),
            cited_text: citation_string(entry, "source"),
            start_page: page,
            end_page:   page,
          }
        end

        private def interaction_citation_span(text : String, entry : JSON::Any, offset : Int32)
          start_index = interaction_citation_index(text, citation_integer(entry, "start_index"))
          end_index = interaction_citation_index(text, citation_integer(entry, "end_index"))
          {
            start_index: start_index.try { |index| offset + index },
            end_index:   end_index.try { |index| offset + index },
            text:        start_index && end_index ? text[start_index...end_index]? : nil,
          }
        end

        # Gemini counts a citation's position in bytes; this is the same
        # position in characters.
        private def interaction_citation_index(text : String, bytes : Int64?) : Int32?
          return if bytes.nil? || bytes < 0

          text.byte_slice?(0, bytes.to_i32).try(&.size)
        end

        private def citation_integer(entry : JSON::Any, key : String) : Int64?
          Support::JSONValue.integer?(interaction_field(entry, key))
        end

        # The first of the fields of *entry* named by *keys* that is set.
        private def citation_string(entry : JSON::Any, *keys : String) : String?
          keys.each do |key|
            value = Support::JSONValue.string?(interaction_field(entry, key))
            return value if value
          end
          nil
        end
      end
    end
  end
end
