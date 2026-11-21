# ported from lib/ruby_llm/file_store/converters/office/outline.rb @ ruby_llm 2.2.3
module CrystalLLM
  class FileStore
    module Converters
      class Office < Base
        # What a Word paragraph's style and numbering make of it: a Markdown
        # heading, or a list marker with the count Word would show. A style
        # is a heading by its outline level, the nearest one along
        # `basedOn`, which also covers localized names, or else by being
        # named `heading 1` to `heading 6`. Numbers are always decimal,
        # without a level's own format or text. Missing or broken parts mark
        # nothing.
        #
        # :nodoc:
        class Outline
          private HEADING_NAME   = /\Aheading ([1-6])\z/i
          private HEADING_LEVELS = 0..5
          private MAX_CHAIN      = 32
          private MAX_LEVEL      =  8
          private NO_LIST        =  0

          # A paragraph style's own properties.
          private class Style
            property named : Int32?
            property based_on : String?
            property outline : Int32?
            property list : Int32?
            property level : Int32?
          end

          # What a style comes to along its `basedOn` chain.
          private record Resolved, heading : Int32?, list : Int32?, level : Int32?

          # A numbering level's start and format.
          private class Level
            property start : Int32 = 0
            property format : String?
          end

          # A list (`w:num`): the abstract numbering it uses, and the start
          # overrides of its levels.
          private class List
            property abstract_num : Int32?
            getter overrides = {} of Int32? => Int32
          end

          # Where `read_numbering` is in the numbering part.
          private class NumberingState
            property abstract_levels : Hash(Int32, Level)?
            property level : Level?
            property list : List?
            property override : Int32?
          end

          def self.read(zip : Zip) : Outline
            new(part(zip, "word/styles.xml"), part(zip, "word/numbering.xml"))
          end

          private def self.part(zip : Zip, name : String) : String?
            zip[name]?
          rescue Zip::Error | Compress::Deflate::Error
            nil
          end

          @styles = {} of String => Style
          @resolved = {} of String? => Resolved
          @abstracts = {} of Int32? => Hash(Int32, Level)
          @lists = {} of Int32? => List
          @counts = {} of Int32? => Hash(Int32, Int32)
          @overridden = {} of {Int32?, Int32} => Bool

          def initialize(styles : String?, numbering : String?)
            read_styles(styles)
            read_numbering(numbering)
          end

          # Returns the marker for a paragraph with these properties of its
          # own, counting it if it is a list item.
          def marker(*, style : String?, list : Int32?, level : Int32?, outline : Int32?) : String
            inherited = resolve(style)
            heading = outline ? heading_of(outline) : inherited.heading
            return "#{"#" * heading} " if heading

            item(list || inherited.list, level || inherited.level || 0)
          end

          private def heading_of(outline : Int32) : Int32?
            outline + 1 if HEADING_LEVELS.includes?(outline)
          end

          private def resolve(id : String?) : Resolved
            @resolved[id] ||= resolve_chain(id)
          end

          # Walks at most MAX_CHAIN styles, which also ends a basedOn cycle.
          # A nearer style's property wins over one it is based on.
          private def resolve_chain(id : String?) : Resolved
            named = outline = list = level = nil
            MAX_CHAIN.times do
              style = id ? @styles[id]? : nil
              break unless style

              named = style.named if named.nil?
              outline = style.outline if outline.nil?
              list = style.list if list.nil?
              level = style.level if level.nil?
              id = style.based_on
            end
            heading = outline.nil? ? named : heading_of(outline)
            Resolved.new(heading, list, level)
          end

          private def item(list_id : Int32?, level : Int32) : String
            return "" if list_id.nil? || list_id == NO_LIST

            list = @lists[list_id]?
            definition = list && @abstracts[list.abstract_num]?.try(&.[level]?)
            return "" unless list && definition

            count = next_count(list_id, list, level, definition)
            render(definition.format, count, level)
          end

          private def render(format : String?, count : Int32, level : Int32) : String
            case format
            when "none"   then ""
            when "bullet" then "#{"  " * level}- "
            else               "#{"  " * level}#{count}. "
            end
          end

          private def next_count(list_id : Int32, list : List, level : Int32, definition : Level) : Int32
            counts = @counts[list.abstract_num] ||= {} of Int32 => Int32
            override = list.overrides[level]?
            if override && !@overridden[{list_id, level}]?
              @overridden[{list_id, level}] = true
              counts[level] = override - 1
            end
            counts[level] = (counts[level]? || (definition.start - 1)) + 1
            counts.reject! { |deeper, _count| deeper > level }
            counts[level]
          end

          private def read_styles(xml : String?) : Nil
            style = nil.as(Style?)
            Markup.scan(xml) do |kind, name, tag|
              next if kind.text? || name.nil?
              next style = nil if kind.close? && name == "style"
              next if kind.close?

              if name == "style"
                style = open_style(tag)
              elsif current = style
                style_property(current, name, tag)
              end
            end
          end

          private def open_style(tag : String?) : Style?
            return unless Markup.prefixed(tag, "type") == "paragraph"

            id = Markup.prefixed(tag, "styleId")
            @styles[id] = Style.new if id
          end

          private def style_property(style : Style, name : String, tag : String?) : Nil
            case name
            when "name"
              Markup.prefixed(tag, "val").to_s[HEADING_NAME, 1]?.try { |level| style.named = level.to_i }
            when "basedOn"    then style.based_on = Markup.prefixed(tag, "val")
            when "outlineLvl" then integer(tag).try { |value| style.outline = value }
            when "numId"      then integer(tag).try { |value| style.list = value }
            when "ilvl"       then level_of(tag).try { |value| style.level = value }
            end
          end

          private def read_numbering(xml : String?) : Nil
            state = NumberingState.new
            Markup.scan(xml) do |kind, name, tag|
              next if kind.text?

              kind.close? ? close_numbering(state, name.to_s) : open_numbering(state, name.to_s, tag)
            end
          end

          private def open_numbering(state : NumberingState, name : String, tag : String?) : Nil
            case name
            when "abstractNum"
              state.abstract_levels = @abstracts[integer(tag, "abstractNumId")] = {} of Int32 => Level
            when "lvl" then open_level(state, tag)
            when "start"
              state.level.try { |level| level.start = integer(tag) || 0 }
            when "numFmt"
              state.level.try { |level| level.format = Markup.prefixed(tag, "val") }
            when "num"
              state.list = @lists[integer(tag, "numId")] = List.new
            when "abstractNumId"
              state.list.try { |list| list.abstract_num = integer(tag) }
            when "lvlOverride"   then state.override = level_of(tag, "ilvl")
            when "startOverride" then start_override(state, integer(tag))
            end
          end

          private def open_level(state : NumberingState, tag : String?) : Nil
            level = level_of(tag, "ilvl")
            levels = state.abstract_levels
            state.level = levels && level ? (levels[level] = Level.new) : nil
          end

          private def start_override(state : NumberingState, value : Int32?) : Nil
            list = state.list
            override = state.override
            list.overrides[override] = value if list && override && value
          end

          private def close_numbering(state : NumberingState, name : String) : Nil
            case name
            when "abstractNum" then state.abstract_levels = nil
            when "lvl"         then state.level = nil
            when "num"         then state.list = nil
            when "lvlOverride" then state.override = nil
            end
          end

          private def integer(tag : String?, attribute : String = "val") : Int32?
            Markup.prefixed(tag, attribute).to_s[/\A\d{1,9}\z/]?.try(&.to_i)
          end

          private def level_of(tag : String?, attribute : String = "val") : Int32?
            level = integer(tag, attribute)
            level if level && level <= MAX_LEVEL
          end
        end
      end
    end
  end
end
