# ported from lib/ruby_llm/file_store/converters/office/markup.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Converters
      class Office < Base
        # Walks the tags of an Office XML part from left to right, so its
        # time grows with the part's size whatever the part holds: nothing
        # backtracks over unclosed tags. Names lose their prefix, since
        # generators pick their own. Parts are Strings of bytes, which need
        # not be valid UTF-8; what a regular expression reads is scrubbed
        # first.
        #
        # The kinds of tag ruby_llm yields as Symbols are `Markup::Kind`
        # values here.
        #
        # :nodoc:
        class Markup
          enum Kind
            Open
            Empty
            Close
            Text
          end

          private ENTITIES        = {"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'"}
          private ENTITY          = /&(?:#(\d+)|#x([[:xdigit:]]+)|(amp|lt|gt|quot|apos));/
          private NAME            = /\A(?:[^\s:\/]+:)?([^\s\/]+)/
          private RELATIONSHIP_ID = /\s[\w.-]+:id[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/
          private ATTRIBUTES      = Hash(String, Regex).new do |patterns, name|
            patterns[name] = /\s#{Regex.escape(name)}[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/
          end
          private PREFIXED = Hash(String, Regex).new do |patterns, name|
            patterns[name] = /\s(?:[\w.-]+:)?#{Regex.escape(name)}[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/
          end
          private SLASH    = 47_u8
          private QUESTION = 63_u8
          private BANG     = 33_u8
          private GREATER  = 62_u8
          private QUOTES   = {34_u8, 39_u8}
          private COMMENT  = "<!--"
          private CDATA    = "<![CDATA["

          # Yields `Kind::Open`, `Kind::Empty`, or `Kind::Close` with each
          # tag's name and its source, and `Kind::Text` with nil and the
          # text between tags, leaving out the elements named in *skip*.
          def self.scan(xml : String?, skip : Array(String) = [] of String, &block : Kind, String?, String? ->) : Nil
            new(xml.to_s, skip, block).run
          end

          # Returns the source of each tag named *name*.
          def self.tags(xml : String?, name : String) : Array(String)
            found = [] of String
            scan(xml) do |kind, tag_name, source|
              found << source if source && tag_name == name && kind != Kind::Close
            end
            found
          end

          # Returns the value of an attribute in a tag's source, unescaped.
          def self.attribute(tag : String?, name : String) : String?
            value(ATTRIBUTES[name], tag)
          end

          # Returns the value of an attribute under any prefix, or none.
          def self.prefixed(tag : String?, name : String) : String?
            value(PREFIXED[name], tag)
          end

          # Returns the prefixed `id` attribute of a tag's source, whatever
          # its prefix, which is how a part refers to a relationship.
          def self.relationship_id(tag : String?) : String?
            value(RELATIONSHIP_ID, tag)
          end

          private def self.value(pattern : Regex, tag : String?) : String?
            match = pattern.match(tag.to_s.scrub)
            unescape(match[1]? || match[2]?) if match
          end

          # Returns *text* as UTF-8, with the entities XML defines replaced.
          def self.unescape(text : String?) : String
            text = text.to_s.scrub
            return text unless text.includes?('&')

            text.gsub(ENTITY) do |_, match|
              if named = match[3]?
                ENTITIES[named]
              elsif decimal = match[1]?
                character(decimal.to_i?)
              else
                character(match[2].to_i?(16))
              end
            end
          end

          private def self.character(code : Int32?) : String
            return "" unless code

            code.chr.to_s
          rescue ArgumentError
            ""
          end

          @position = 0
          @skipping : String? = nil
          @depth = 0

          def initialize(@xml : String, @skip : Array(String), @block : Proc(Kind, String?, String?, Nil))
          end

          def run : Nil
            while start = @xml.byte_index('<'.ord, @position)
              if start > @position && !@skipping
                @block.call(Kind::Text, nil, @xml.byte_slice(@position, start - @position))
              end
              finish = end_of(start)
              break unless finish

              @position = finish + 1
              tag(start, finish)
            end
          end

          private def end_of(start : Int32) : Int32?
            case @xml.byte_at?(start + 1)
            when QUESTION then ending("?>", start)
            when BANG     then declaration_end(start)
            else               tag_end(start)
            end
          end

          private def declaration_end(start : Int32) : Int32?
            return ending("-->", start + COMMENT.bytesize) if at?(COMMENT, start)

            at?(CDATA, start) ? ending("]]>", start + CDATA.bytesize) : @xml.byte_index('>'.ord, start)
          end

          private def tag_end(start : Int32) : Int32?
            position = start + 1
            while byte = @xml.byte_at?(position)
              return position if byte == GREATER

              if QUOTES.includes?(byte)
                closing = @xml.byte_index(byte, position + 1)
                return unless closing

                position = closing
              end
              position += 1
            end
          end

          private def ending(delimiter : String, position : Int32) : Int32?
            found = @xml.byte_index(delimiter, position)
            found + delimiter.bytesize - 1 if found
          end

          private def at?(markup : String, position : Int32) : Bool
            position + markup.bytesize <= @xml.bytesize &&
              @xml.to_slice[position, markup.bytesize] == markup.to_slice
          end

          private def tag(start : Int32, finish : Int32) : Nil
            first = @xml.byte_at?(start + 1)
            return if first == QUESTION
            return cdata(start, finish) if first == BANG

            if first == SLASH
              closing(name_of(@xml.byte_slice(start + 2, finish - start - 2)))
            else
              opening(@xml.byte_slice(start + 1, finish - start - 1))
            end
          end

          # Readers unescape the text they are given, and CDATA has no entities.
          private def cdata(start : Int32, finish : Int32) : Nil
            return if @skipping || !at?(CDATA, start)

            from = start + CDATA.bytesize
            @block.call(Kind::Text, nil, @xml.byte_slice(from, finish - from - 2).gsub("&", "&amp;"))
          end

          private def opening(source : String) : Nil
            name = name_of(source)
            empty = source.bytesize > 0 && source.byte_at(source.bytesize - 1) == SLASH
            return count(name, empty) if @skipping
            return start_skipping(name) if !empty && @skip.includes?(name)

            @block.call(empty ? Kind::Empty : Kind::Open, name, source)
          end

          private def closing(name : String) : Nil
            return @block.call(Kind::Close, name, nil) unless skipping = @skipping

            @depth -= 1 if name == skipping
            @skipping = nil if @depth.zero?
          end

          private def count(name : String, empty : Bool) : Nil
            @depth += 1 if name == @skipping && !empty
          end

          private def start_skipping(name : String) : Nil
            @skipping = name
            @depth = 1
          end

          private def name_of(source : String) : String
            source.scrub[NAME, 1]? || ""
          end
        end
      end
    end
  end
end
