# ported from lib/ruby_llm/file_store/converters/office.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Converters
      # Reads the text of Word documents, Excel workbooks, and PowerPoint
      # decks (.docx, .xlsx, .pptx) on this machine, with no service and no
      # cost: a paragraph per line, a table or sheet row per line with tabs
      # between cells, and a heading for each sheet and slide, with a
      # slide's speaker notes under it. Excel dates read as dates, like
      # 2026-03-31. Text comes back in document order, without layout or
      # images.
      #
      # ruby_llm's module of functions is a converter class here whose class
      # methods are those functions. Like upstream it is written in the
      # language itself (its own zip reader and XML scanner) and needs no
      # program or library beyond zlib.
      class Office < Base
        # :nodoc:
        TYPES = {
          "application/vnd.openxmlformats-officedocument.wordprocessingml.document"   => "document",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"         => "workbook",
          "application/vnd.openxmlformats-officedocument.presentationml.presentation" => "deck",
        }

        # :nodoc:
        MAX_SIZE = 50 * 1024 * 1024

        # The most bytes a file may inflate to, and its workbook text come
        # to, in all. Specs lower it.
        #
        # :nodoc:
        class_property max_size : Int32 = MAX_SIZE

        # Returns the text of *attachment*, or nil when it is not a document,
        # workbook, or deck it can read. A file it can't read never raises.
        def self.call(attachment : Attachment) : String?
          kind = TYPES[attachment.mime_type]?
          return unless kind

          zip = Zip.new(attachment.content.to_s)
          case kind
          when "document" then document(zip)
          when "workbook" then workbook(zip)
          else                 deck(zip)
          end
        rescue Zip::Error | Compress::Deflate::Error
          nil
        rescue error : Exception
          CrystalLLM.logger.warn { "Could not read an Office file: #{error.class}" }
          nil
        end

        # Returns true: it reads files on this machine, for free.
        def self.local? : Bool
          true
        end

        # :ditto:
        def call(attachment : Attachment) : String?
          Office.call(attachment)
        end

        # :ditto:
        def local? : Bool
          true
        end

        private def self.document(zip : Zip) : String
          xml = zip["word/document.xml"]?
          Prose.lines(xml, outline: Outline.read(zip)).join("\n")
        end

        private def self.workbook(zip : Zip) : String
          sheets = parts(zip, "xl/workbook.xml", "sheet", %r{\Axl/worksheets/[^/]+\.xml\z})
          Workbook.new(zip, sheets).text
        end

        private def self.deck(zip : Zip) : String
          slides = parts(zip, "ppt/presentation.xml", "sldId", %r{\Appt/slides/[^/]+\.xml\z})
          slides.map_with_index do |(part, _tag), index|
            notes = notes_of(zip, part)
            sections = ["## Slide #{index + 1}", Prose.lines(zip[part]?).join("\n")]
            sections << "Speaker notes:\n#{notes.join("\n")}" unless notes.empty?
            sections.reject(&.empty?).join("\n\n")
          end.join("\n\n")
        end

        private def self.notes_of(zip : Zip, slide : String) : Array(String)
          notes = relationships(zip, slide).find { |relationship| relationship[:type].try(&.ends_with?("/notesSlide")) }
          notes ? Prose.lines(zip[notes[:target]]?) : [] of String
        end

        # Returns each part the *owner* lists with a *tag*, in its order,
        # with that tag, or the parts matching *fallback* in name order when
        # the listing doesn't resolve.
        private def self.parts(zip : Zip, owner : String, tag : String, fallback : Regex) : Array({String, String?})
          targets = {} of String? => String
          relationships(zip, owner).each { |relationship| targets[relationship[:id]] = relationship[:target] }
          listed = [] of {String, String?}
          Markup.tags(zip[owner]?, tag).each do |element|
            part = targets[Markup.relationship_id(element)]?
            listed << {part, element.as(String?)} if part && zip.includes?(part)
          end
          return listed unless listed.empty?

          names = zip.names.select { |name| name.scrub.matches?(fallback) }
          names.sort_by { |name| name.scrub[/\d+/]?.try(&.to_i?) || 0 }.map { |name| {name, nil.as(String?)} }
        end

        private def self.relationships(zip : Zip, part : String) : Array(NamedTuple(id: String?, type: String?, target: String))
          folder, _, file = part.rpartition('/')
          Markup.tags(zip["#{folder}/_rels/#{file}.rels"]?, "Relationship").map do |element|
            {id:     Markup.attribute(element, "Id"),
             type:   Markup.attribute(element, "Type"),
             target: resolve(folder, Markup.attribute(element, "Target").to_s)}
          end
        end

        private def self.resolve(folder : String, target : String) : String
          target = target.tr("\\", "/")
          segments = target.starts_with?('/') ? [] of String : folder.split('/').reject(&.empty?)
          target.split('/').each do |segment|
            next if segment.empty? || segment == "."

            segment == ".." ? segments.pop? : segments.push(segment)
          end
          segments.join('/')
        end
      end
    end
  end
end

require "./office/zip"
require "./office/markup"
require "./office/prose"
require "./office/outline"
require "./office/workbook"
