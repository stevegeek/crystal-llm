# ported from lib/ruby_llm/file_store/converters/office/workbook.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Converters
      class Office < Base
        # Reads the sheets of an Excel workbook: a heading for each, and a
        # line with tabs between cells for each row that holds anything.
        # Dates are counted from the epoch in plain arithmetic (ruby_llm uses
        # Date), so every serial Excel allows reads as a date.
        #
        # :nodoc:
        class Workbook
          # What a cell's number format shows of a date.
          private enum DateKind
            Calendar
            Clock
          end

          private MAX_COLUMN                =    16_384
          private MAX_SERIAL                = 2_958_465
          private SECONDS_A_DAY             =    86_400
          private BUILT_IN_CALENDAR_FORMATS = (14..17).to_a + [22] + (27..31).to_a + [36, 50, 51, 54, 57, 58]
          private BUILT_IN_CLOCK_FORMATS    = (18..21).to_a + (32..35).to_a + [45, 47, 52, 53, 55, 56]
          private NON_TOKENS                = /"[^"]*"|\\.|_.|\*.|\[[^\]]*\]/
          private TRUTHY                    = %w[1 true on]

          @strings = [] of String
          @date_styles = [] of DateKind?
          @date1904 = false
          @size = 0
          @lines = [] of String
          @row : Array(String)?
          @cell : String?
          @value : String::Builder?
          @capturing = false

          def initialize(@zip : Zip, @sheets : Array({String, String?}))
          end

          def text : String
            @strings = shared_strings
            @date_styles = date_styles
            @date1904 = date1904?
            @sheets.map_with_index do |(part, tag), index|
              (["## #{Markup.attribute(tag, "name") || "Sheet #{index + 1}"}"] + rows(@zip[part]?)).join("\n")
            end.join("\n\n")
          end

          private def shared_strings : Array(String)
            strings = [] of String
            capturing = false
            Markup.scan(@zip["xl/sharedStrings.xml"]?, skip: %w[rPh]) do |kind, name, content|
              case name
              when "si" then strings << "" unless kind.close?
              when "t"  then capturing = kind.open?
              when nil  then strings[-1] += Markup.unescape(content) if capturing && !strings.empty?
              end
            end
            strings
          end

          private def rows(xml : String?) : Array(String)
            @lines = [] of String
            @row = @cell = @value = nil
            @capturing = false
            Markup.scan(xml, skip: %w[rPh f]) do |kind, name, content|
              case kind
              in .open?  then opened(name.to_s, content)
              in .empty? then (row = @row) && name == "c" ? place(row, content, "") : nil
              in .text?  then (value = @value) && @capturing ? value << content : nil
              in .close? then closed(name.to_s)
              end
            end
            @lines
          end

          private def opened(name : String, tag : String?) : Nil
            case name
            when "row" then @row = [] of String
            when "c"
              @cell = tag
              @value = String::Builder.new
            when "v", "t" then @capturing = true
            end
          end

          private def closed(name : String) : Nil
            case name
            when "v", "t" then @capturing = false
            when "c"
              row = @row
              cell = @cell
              place(row, cell, render(cell, @value.try(&.to_s) || "")) if row && cell
            when "row"
              @row.try { |row| add_row(@lines, row) }
              @row = nil
            end
          end

          private def add_row(lines : Array(String), row : Array(String)) : Nil
            return if row.all?(&.empty?)

            line = row.join("\t") { |cell| cell.tr("\t\r\n", "   ") }
            @size += line.bytesize
            raise Zip::Error.new("workbook too large") if @size > Office.max_size

            lines << line
          end

          private def place(row : Array(String), tag : String?, value : String) : Nil
            if column = column_of(tag)
              (column - row.size).times { row << "" } if column > row.size
            end
            row << value
          end

          private def column_of(tag : String?) : Int32?
            letters = Markup.attribute(tag, "r").to_s[/\A([A-Z]{1,3})\d+\z/, 1]?
            return unless letters

            column = letters.each_char.reduce(0) { |sum, letter| (sum * 26) + letter.ord - 64 }
            column - 1 if column <= MAX_COLUMN
          end

          private def render(tag : String, value : String) : String
            return "" if value.empty?

            case Markup.attribute(tag, "t")
            when "s"      then shared_string(value)
            when "b"      then value == "1" ? "TRUE" : "FALSE"
            when nil, "n" then number(tag, Markup.unescape(value))
            else               Markup.unescape(value)
            end
          end

          private def shared_string(value : String) : String
            value.matches?(/\A\s*\d/) ? @strings[Workbook.ruby_to_i(value)]? || "" : ""
          end

          private def number(tag : String, value : String) : String
            style = Markup.attribute(tag, "s")
            kind = Workbook.ruby_at(@date_styles, Workbook.ruby_to_i(style)) if style
            return value unless kind

            serial = value.to_f?
            serial && serial >= 0 && serial <= MAX_SERIAL ? date(serial, kind) || value : value
          end

          private def date(serial : Float64, kind : DateKind) : String?
            day = serial.floor.to_i64
            seconds = ((serial - day) * SECONDS_A_DAY).round(:ties_away).to_i64
            if seconds == SECONDS_A_DAY
              day += 1
              seconds = 0_i64
            end
            time = "%02d:%02d:%02d" % {seconds // 3600, seconds % 3600 // 60, seconds % 60}
            return time if day.zero? && seconds.positive? && (!@date1904 || kind.clock?)

            calendar = calendar_day(day)
            return unless calendar

            seconds.zero? ? calendar : "#{calendar} #{time}"
          end

          # Excel counts 1900 as a leap year, so serial 60 is a day that never
          # was, and the serials after it are one day ahead of the calendar.
          private def calendar_day(day : Int64) : String?
            return Workbook.iso_date(Workbook.days_from_civil(1904, 1, 1) + day) if @date1904
            return if day.zero?
            return "1900-02-29" if day == 60

            Workbook.iso_date(Workbook.days_from_civil(1899, 12, day < 60 ? 31 : 30) + day)
          end

          private def date_styles : Array(DateKind?)
            formats = {} of Int32 => String?
            styles = [] of DateKind?
            in_cell_formats = false
            Markup.scan(@zip["xl/styles.xml"]?) do |kind, name, tag|
              case name
              when "numFmt"
                formats[Workbook.ruby_to_i(Markup.attribute(tag, "numFmtId"))] = Markup.attribute(tag, "formatCode")
              when "cellXfs"
                in_cell_formats = kind.open?
              when "xf"
                if in_cell_formats && tag
                  styles << date_format(Workbook.ruby_to_i(Markup.attribute(tag, "numFmtId")), formats)
                end
              end
            end
            styles
          end

          private def date_format(id : Int32, formats : Hash(Int32, String?)) : DateKind?
            code = formats[id]?
            return built_in_date_format(id) unless code
            return if code.matches?(/\[(?:h+|m+|s+)\]/i)

            tokens = code.gsub(NON_TOKENS, "")
            return unless tokens.matches?(/[ymdhs]/i)

            conditional = code.scan(NON_TOKENS).any?(&.[0].matches?(/\A\[[<>=]/))
            !conditional && calendar?(tokens.partition(';').first) ? DateKind::Calendar : DateKind::Clock
          end

          private def calendar?(code : String) : Bool
            code.matches?(/[yd]/i) || calendar_month?(code)
          end

          private def built_in_date_format(id : Int32) : DateKind?
            return DateKind::Calendar if BUILT_IN_CALENDAR_FORMATS.includes?(id)

            DateKind::Clock if BUILT_IN_CLOCK_FORMATS.includes?(id)
          end

          # An `m` is a month unless it follows an hour or comes before
          # seconds.
          private def calendar_month?(code : String) : Bool
            tokens = [""] + code.downcase.scan(/am\/pm|a\/p|m+|[hs]/).map(&.[0]) + [""]
            tokens.each_cons(3).any? do |(previous, token, following)|
              token.starts_with?('m') && (token.size > 2 || (previous != "h" && following != "s"))
            end
          end

          private def date1904? : Bool
            Markup.tags(@zip["xl/workbook.xml"]?, "workbookPr").any? do |tag|
              TRUTHY.includes?(Markup.attribute(tag, "date1904"))
            end
          end

          # Ruby's `String#to_i`: the leading integer, or 0.
          #
          # :nodoc:
          def self.ruby_to_i(text : String?) : Int32
            text.to_s.match(/\A\s*([+-]?\d+)/).try(&.[1].to_i?) || 0
          end

          # Ruby's `Array#[]` with an Integer: a negative index counts from
          # the end, and one outside the array is nil.
          #
          # :nodoc:
          def self.ruby_at(array : Array(T), index : Int32) : T? forall T
            array[index]?
          end

          # Days since 1970-01-01 of a proleptic Gregorian date.
          #
          # :nodoc:
          def self.days_from_civil(year : Int64, month : Int64, day : Int64) : Int64
            year -= 1 if month <= 2
            era = (year >= 0 ? year : year - 399) // 400
            year_of_era = year - era * 400
            day_of_year = (153 * (month + (month > 2 ? -3 : 9)) + 2) // 5 + day - 1
            day_of_era = year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year
            era * 146_097 + day_of_era - 719_468
          end

          # The ISO 8601 date *days* after 1970-01-01.
          #
          # :nodoc:
          def self.iso_date(days : Int64) : String
            days += 719_468
            era = (days >= 0 ? days : days - 146_096) // 146_097
            day_of_era = days - era * 146_097
            year_of_era = (day_of_era - day_of_era // 1460 + day_of_era // 36_524 - day_of_era // 146_096) // 365
            year = year_of_era + era * 400
            day_of_year = day_of_era - (365 * year_of_era + year_of_era // 4 - year_of_era // 100)
            month_index = (5 * day_of_year + 2) // 153
            day = day_of_year - (153 * month_index + 2) // 5 + 1
            month = month_index < 10 ? month_index + 3 : month_index - 9
            year += 1 if month <= 2
            "%04d-%02d-%02d" % {year, month, day}
          end
        end
      end
    end
  end
end
