# ported from lib/ruby_llm/file_store/converters/office/prose.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Converters
      class Office < Base
        # Reads the paragraphs and tables of a Word part or a slide: a line
        # for each paragraph, and a line with tabs between cells for each
        # table row. Word and PowerPoint share these element names.
        #
        # :nodoc:
        class Prose
          private SKIPPED             = %w[tabs tabLst pPrChange rPr tblPr tcPr trPr sectPr Fallback]
          private BREAKS              = {"tab" => "\t", "br" => "\n", "cr" => "\n", "noBreakHyphen" => "-"}
          private UNREAD_PLACEHOLDERS = %w[sldNum hdr ftr dt sldImg]

          # A paragraph being read: its text so far, its own properties, and
          # its marker once worked out.
          private class Paragraph
            property text : String = ""
            property style : String?
            property list : Int32?
            property level : Int32?
            property outline : Int32?
            property? marked : Bool = false
            property marker : String?
          end

          def self.lines(xml : String?, outline : Outline? = nil) : Array(String)
            new(outline).read(xml)
          end

          @sinks : Array(Array(String))
          @paragraphs = [] of Paragraph
          @rows = [] of Array(String)
          @shapes = [] of Bool
          @capturing = false

          def initialize(@outline : Outline? = nil)
            @sinks = [[] of String]
          end

          def read(xml : String?) : Array(String)
            Markup.scan(xml, skip: SKIPPED) do |kind, name, content|
              case kind
              in .text?  then text(content)
              in .open?  then opened(name.to_s, content)
              in .empty? then empty(name.to_s, content)
              in .close? then close(name.to_s)
              end
            end
            @sinks.first
          end

          private def text(content : String?) : Nil
            if @capturing && (paragraph = @paragraphs.last?)
              paragraph.text += Markup.unescape(content)
            end
          end

          private def opened(name : String, tag : String?) : Nil
            case name
            when "p"  then open_paragraph
            when "t"  then @capturing = true
            when "tr" then @rows << [] of String
            when "tc" then @sinks << [] of String
            when "sp" then open_shape
            when "ph" then placeholder(tag)
            else           leaf(name, tag)
            end
          end

          private def empty(name : String, tag : String?) : Nil
            case name
            when "tc" then @rows.last?.try(&.push(""))
            when "ph" then placeholder(tag)
            else           leaf(name, tag)
            end
          end

          private def leaf(name : String, tag : String?) : Nil
            paragraph = @paragraphs.last?
            return unless paragraph

            case name
            when "pStyle"     then paragraph.style = Markup.prefixed(tag, "val")
            when "numId"      then paragraph.list = number(tag)
            when "ilvl"       then paragraph.level = number(tag)
            when "outlineLvl" then paragraph.outline = number(tag)
            else                   BREAKS[name]?.try { |text| paragraph.text += text }
            end
          end

          private def number(tag : String?) : Int32?
            Markup.prefixed(tag, "val").to_s[/\A\d{1,9}\z/]?.try(&.to_i)
          end

          private def close(name : String) : Nil
            case name
            when "t"  then @capturing = false
            when "p"  then close_paragraph
            when "tc" then close_cell
            when "tr" then close_row
            when "sp" then close_shape
            end
          end

          # A paragraph inside another, as in a text box, comes between the
          # text around it, so what the outer one holds so far goes first.
          private def open_paragraph : Nil
            outer = @paragraphs.last?
            emit(outer) if outer && !outer.text.empty?
            @paragraphs << Paragraph.new
          end

          private def close_paragraph : Nil
            paragraph = @paragraphs.pop?
            emit(paragraph) if paragraph
          end

          private def emit(paragraph : Paragraph) : Nil
            marker = marker_of(paragraph)
            text = paragraph.text
            paragraph.text = ""
            return if text.empty? || (!marker.to_s.empty? && text.each_char.all?(&.whitespace?))

            paragraph.marker = nil
            @sinks.last << "#{marker}#{text}"
          end

          # A list item counts wherever it is, but a table row keeps to one
          # line of plain cells. The marker waits for text that isn't blank.
          private def marker_of(paragraph : Paragraph) : String?
            outline = @outline
            return paragraph.marker if paragraph.marked? || outline.nil?

            paragraph.marked = true
            marker = outline.marker(style: paragraph.style, list: paragraph.list, level: paragraph.level,
              outline: paragraph.outline)
            @sinks.size == 1 ? (paragraph.marker = marker) : nil
          end

          private def close_cell : Nil
            return unless @sinks.size > 1

            cell = @sinks.pop.join(' ').tr("\t\n", "  ")
            @rows.last?.try(&.push(cell))
          end

          private def close_row : Nil
            row = @rows.pop?
            @sinks.last << row.join("\t") if row && row.any? { |cell| !cell.empty? }
          end

          private def open_shape : Nil
            @sinks << [] of String
            @shapes << false
          end

          private def placeholder(tag : String?) : Nil
            if !@shapes.empty? && UNREAD_PLACEHOLDERS.includes?(Markup.attribute(tag, "type"))
              @shapes[-1] = true
            end
          end

          private def close_shape : Nil
            return if @sinks.size <= 1 || @shapes.empty?

            lines = @sinks.pop
            @sinks.last.concat(lines) unless @shapes.pop
          end
        end
      end
    end
  end
end
