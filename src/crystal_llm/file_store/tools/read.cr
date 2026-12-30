# ported from lib/ruby_llm/file_store/tools/read.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # The `read_file` tool: a range of a file's text, by lines or by
      # characters, with the text a converter makes of other files. Images,
      # and PDFs no converter reads, come back as an attachment the model
      # sees.
      #
      # :nodoc:
      class Read < Base
        MAX_LINES      =  1_000
        MAX_CHARACTERS = 20_000
        MAX_LINE       =  2_000
        UNITS          = %w[lines characters]

        # The limits a read keeps to. Specs lower them.
        class_property max_lines : Int32 = MAX_LINES
        class_property max_characters : Int32 = MAX_CHARACTERS
        class_property max_line : Int32 = MAX_LINE

        def self.tool_name : String
          "read_file"
        end

        def description : String?
          "Reads a file. Text comes back with line numbers, #{MAX_LINES} lines or #{MAX_CHARACTERS} characters " \
          "at a time: pass offset and limit to read further, and unit \"characters\" for very long lines. " \
          "After search_files, read just the lines around a match with offset and limit. Documents a " \
          "converter reads come back as text, and other images and PDFs as the file itself."
        end

        def parameters_schema : Hash(String, JSON::Any)?
          schema({
            "type"       => "object",
            "properties" => {
              "path"   => {"type" => "string", "description" => "The file to read"},
              "offset" => {"type" => %w[integer null],
                           "description" => "The line to start at, from 1, or the character, from 0"},
              "limit" => {"type" => %w[integer null], "description" => "How many lines or characters to read"},
              "unit"  => {"type" => %w[string null], "enum" => UNITS.map { |unit| JSON::Any.new(unit) } + [JSON::Any.new(nil)],
                         "description" => "lines (the default) or characters"},
            },
            "required"             => %w[path],
            "additionalProperties" => false,
          })
        end

        # Returns whether *path* names a folder of the store rather than a
        # file, for a native editor whose view command takes either.
        #
        # :nodoc:
        def folder?(path : String) : Bool
          folder = path_for(path)
          store[folder].nil? && !store.list(folder).empty?
        rescue ToolError | ArgumentError
          false
        end

        def execute(path : String, offset : Int64? = nil, limit : Int64? = nil, unit : String? = nil)
          seen = nil.as({String, String}?)
          result = guarded do
            file = file_at(path)
            unit = (unit || "lines").to_s
            raise ToolError.new("unit is lines or characters, not #{unit}.") unless UNITS.includes?(unit)

            text, digest = contents(file)
            seen = {file.path, digest}
            next unreadable(file) if text.nil?
            next "#{file.path} is empty." if text.empty?

            unit == "characters" ? characters(file, text, offset, limit) : lines(file, text, offset, limit)
          end
          if (read = seen) && !result.as?(JSON::Any).try(&.as_h?)
            store.record_read(read[0], read[1])
          end
          result
        end

        private def contents(file : StoredFile) : {String?, String}
          return {"", file.digest || FileStore.digest("")} if file.byte_size.zero?

          store.text_with_digest(file, config: config)
        end

        private def lines(file : StoredFile, text : String, offset : Int64?, limit : Int64?) : String
          all = text.lines(chomp: false)
          start = Math.max(offset || 0_i64, 1_i64)
          if start > all.size && !all.empty?
            raise ToolError.new("#{file.path} has #{all.size} lines; offset #{start} is past the end.")
          end

          count = limit && limit > 0 ? Math.min(limit, Read.max_lines.to_i64) : Read.max_lines.to_i64
          shown = [] of String
          size = 0
          all.skip(start.to_i - 1).first(count.to_i).each_with_index do |line, index|
            line = shorten(line.chomp)
            break if size + line.size > Read.max_characters && !shown.empty?

            shown << "%6d\t%s" % {start + index, line}
            size += line.size
          end
          last = start + shown.size - 1
          ([header(file, "lines #{start}-#{last} of #{all.size}")] + shown + [more_lines(all.size, last)])
            .compact.join("\n")
        end

        private def characters(file : StoredFile, text : String, offset : Int64?, limit : Int64?) : String
          start = Math.max(offset || 0_i64, 0_i64)
          count = limit && limit > 0 ? Math.min(limit, Read.max_characters.to_i64) : Read.max_characters.to_i64
          if start > text.size
            raise ToolError.new("#{file.path} has #{text.size} characters; offset #{start} is past the end.")
          end

          part = text[start.to_i, count.to_i]
          finish = start + part.size
          more = "[#{text.size - finish} more characters. Continue with offset #{finish}.]" if finish < text.size
          [header(file, "characters #{start}-#{finish} of #{text.size}"), part, more].compact.join("\n")
        end

        private def header(file : StoredFile, range : String) : String
          source = " (text read from #{file.content_type})" unless file.text?
          "#{file.path}#{source}, #{range}:"
        end

        private def more_lines(total : Int, last : Int) : String?
          "[#{total - last} more lines. Continue with offset #{last + 1}.]" if last < total
        end

        private def shorten(line : String) : String
          limit = Read.max_line
          return line if line.size <= limit

          "#{line[0, limit]} [line cut: #{line.size - limit} more characters, read them with unit characters]"
        end

        private def unreadable(file : StoredFile)
          type = Files::MimeType
          if type.image?(file.content_type) || type.pdf?(file.content_type)
            return Tool.result(["#{file.path} (#{file.content_type}, #{file.human_size}) is attached to this result.",
                                store.attachment(file.path, file: file)])
          end

          Tool.result({"error" => "#{file.path} is #{file.content_type} and has no text to read. Work with it in code " \
                                  "if you can run code, or describe it from its name."})
        end
      end
    end
  end
end
