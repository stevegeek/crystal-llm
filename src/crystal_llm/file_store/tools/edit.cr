# ported from lib/ruby_llm/file_store/tools/edit.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # The `edit_file` tool: replaces exact spans of text files, one or
      # several in a call, all or none.
      #
      # :nodoc:
      class Edit < Base
        # :nodoc:
        record Change, label : String, path : String?, old_text : String?, new_text : String?, replace_all : Bool,
          whole_lines : Bool = false, end_of_file : Bool = false

        private LINE_ENDING = /\r?\n\z/

        def self.tool_name : String
          "edit_file"
        end

        def description : String?
          "Changes text files you have read by replacing old_text, which must appear exactly once, with " \
          "new_text. A text file attached to the question counts as read, at its file name. Include " \
          "surrounding text to make old_text unique, or set replace_all. Pass edits for several changes in " \
          "one call, to one file or several: they apply in order, all or none."
        end

        def parameters_schema : Hash(String, JSON::Any)?
          schema({
            "type"       => "object",
            "properties" => {
              "path"        => {"type" => %w[string null], "description" => "The file to change"},
              "old_text"    => {"type" => %w[string null], "description" => "The exact text to replace"},
              "new_text"    => {"type" => %w[string null], "description" => "The text to put in its place"},
              "replace_all" => {"type" => %w[boolean null], "description" => "Replace every occurrence"},
              "edits"       => {"type" => %w[array null], "description" => "Several changes; each may name a path",
                          "items" => edit_schema},
            },
            "additionalProperties" => false,
          })
        end

        # *insert_line* is not in the schema the model sees: it carries the
        # insert command of a provider's native editor, which CrystalLLM turns
        # into this call. So do `whole_lines` and `end_of_file` in an edit,
        # for a native patch: its old_text matches only complete lines, and
        # with `end_of_file` only the last ones. *edits* is a `JSON::Any`, so
        # one that is no array is answered with what it should be.
        def execute(path : String? = nil, old_text : String? = nil, new_text : String? = nil,
                    replace_all : Bool? = false, edits : JSON::Any? = nil, insert_line : Int64? = nil)
          return insert(path, insert_line, new_text) if insert_line

          edits = nil if edits.try(&.raw.nil?)
          guarded_write do |write|
            if edits && (old_text || new_text)
              raise ToolError.new("Pass old_text and new_text, or edits, not both.")
            end

            changes = changes_for(path, old_text, new_text, replace_all == true, edits)
            store.with_lock do
              files = apply(changes)
              write_all(files, write) || report(files)
            end
          end
        end

        private def insert(path : String?, line : Int64, text : String?) : ToolResult
          guarded_write do |write|
            store.with_lock do
              path = path_for(path.to_s)
              content = contents(path)
              lines = content.lines(chomp: false)
              unless 0 <= line <= lines.size
                raise ToolError.new("insert_line must be between 0 and #{lines.size}, the lines in #{path}.")
              end
              raise ToolError.new("Pass new_text, the text to insert.") if text.nil?

              index = line.to_i
              lines[index - 1] += "\n" if index > 0 && !lines[index - 1].ends_with?("\n")
              lines.insert(index, text.ends_with?("\n") || index == lines.size ? text : "#{text}\n")
              write.call(path, with_endings_of(content, lines.join))
              "Inserted the text after line #{line} of #{path}."
            end
          end
        end

        private def edit_schema : Hash(String, JSON::Any)
          schema({
            "type"       => "object",
            "properties" => {
              "path"        => {"type" => %w[string null]},
              "old_text"    => {"type" => "string"},
              "new_text"    => {"type" => "string"},
              "replace_all" => {"type" => %w[boolean null]},
            },
            "required"             => %w[old_text new_text],
            "additionalProperties" => false,
          })
        end

        private def changes_for(path : String?, old_text : String?, new_text : String?, replace_all : Bool,
                                edits : JSON::Any?) : Array(Change)
          return batch(path, edits) unless edits.nil?
          raise ToolError.new("Pass path.") if path.to_s.strip.empty?

          [Change.new("", path, old_text, new_text, replace_all)]
        end

        private def batch(path : String?, edits : JSON::Any) : Array(Change)
          edits = edits.as_a? || raise ToolError.new("edits must be an array of objects.")
          raise ToolError.new("edits is empty.") if edits.empty?

          edits.map_with_index do |edit, index|
            fields = edit.as_h? || raise ToolError.new(
              "Edit #{index + 1} is not an object. Pass each edit as an object with old_text and new_text.")
            target = text(fields["path"]?) || path
            if target.to_s.strip.empty?
              raise ToolError.new("Edit #{index + 1} has no path. Pass path, or a path in each edit.")
            end

            Change.new("Edit #{index + 1}: ", target, text(fields["old_text"]?), text(fields["new_text"]?),
              Support::JSONValue.truthy?(fields["replace_all"]?), Support::JSONValue.truthy?(fields["whole_lines"]?),
              Support::JSONValue.truthy?(fields["end_of_file"]?))
          end
        end

        # A value of an edit as Ruby's `to_s` would give it, or nil for none.
        private def text(value : JSON::Any?) : String?
          return if value.nil? || value.raw.nil?

          value.as_s? || value.to_s
        end

        private def apply(changes : Array(Change)) : Hash(String, {String, Int32})
          files = {} of String => {String, Int32}
          changes.each do |change|
            path = labelled(change) { path_for(change.path.to_s) }
            files[path] ||= labelled(change) { {contents(path), 0} }
            content, count = labelled(change) { replace(files[path][0], path, change) }
            files[path] = {content, files[path][1] + count}
          end
          files
        end

        # Returns the error once a write fails after others landed, instead
        # of raising, so a store's transaction keeps what the answer reports.
        private def write_all(files : Hash(String, {String, Int32}), write : Writer) : JSON::Any?
          changed = [] of String
          begin
            files.each do |path, (content, _count)|
              write.call(path, content)
              changed << path
            end
            nil
          rescue error : FileStoreFullError | IO::Error
            raise error if changed.empty? || (error.is_a?(IO::Error) && error.os_error.nil?)

            reason = error.is_a?(IO::Error) ? Base.system_message(error) : error.message
            JSON::Any.new({"error" => JSON::Any.new("#{reason} These files already changed: #{changed.join(", ")}.")})
          end
        end

        private def labelled(change : Change, & : -> T) : T forall T
          yield
        rescue error : ToolError
          raise ToolError.new("#{change.label}#{error.message}")
        end

        private def contents(path : String) : String
          file = store[path] || raise ToolError.new("There is no file at #{path}. #{missing_hint(path)}")
          fresh!(file)
          text_of(file)
        end

        private def replace(content : String, path : String, change : Change) : {String, Int32}
          new_text = change.new_text
          raise ToolError.new("Pass new_text, or an empty string to delete old_text.") if new_text.nil?

          old_text = with_endings_of(content, change.old_text.to_s)
          new_text = with_endings_of(content, new_text)
          found = change.whole_lines ? lines_pattern(old_text, change.end_of_file) : old_text
          count = old_text.empty? ? 0 : occurrences(content, found)
          raise ToolError.new("old_text does not appear in #{path}.") if count.zero?
          if count > 1 && !change.replace_all
            raise ToolError.new("old_text appears #{count} times in #{path}. Add the text around it to make " \
                                "it unique, or set replace_all.")
          end

          {substitute(content, found, new_text, change), count}
        end

        private def substitute(content : String, found : String, new_text : String, change : Change) : String
          change.replace_all ? content.gsub(found, new_text) : content.sub(found, new_text)
        end

        private def substitute(content : String, found : Regex, new_text : String, change : Change) : String
          if change.replace_all
            content.gsub(found) { |_, match| lines_with_ending(new_text, match["ending"]) }
          else
            content.sub(found) { |_, match| lines_with_ending(new_text, match["ending"]) }
          end
        end

        private def lines_pattern(text : String, end_of_file : Bool) : Regex
          ending = end_of_file ? "(?:\\r?\\n)?\\z" : "\\r?\\n|\\z"
          Regex.new("^#{Regex.escape(text.sub(LINE_ENDING, ""))}(?<ending>#{ending})", Regex::Options::MULTILINE)
        end

        private def lines_with_ending(text : String, ending : String) : String
          text.empty? ? "" : "#{text.sub(LINE_ENDING, "")}#{ending}"
        end

        private def with_endings_of(content : String, text : String) : String
          crlf = content.includes?("\r\n") && !content.matches?(/(?<!\r)\n/)
          crlf ? text.gsub(/\r?\n/, "\r\n") : text
        end

        private def occurrences(content : String, pattern : Regex) : Int32
          content.scan(pattern).size
        end

        # Counts the occurrences of *text* in *content* that do not overlap,
        # as Ruby's `String#scan` does.
        private def occurrences(content : String, text : String) : Int32
          count = 0
          position = 0
          while found = content.byte_index(text, position)
            count += 1
            position = found + text.bytesize
          end
          count
        end

        private def report(files : Hash(String, {String, Int32})) : String
          count = files.values.sum(&.[1])
          replaced = "Replaced #{count} #{count == 1 ? "occurrence" : "occurrences"}"
          return "#{replaced} in #{files.keys.first}." if files.size == 1

          "#{replaced} in #{files.size} files: #{files.keys.join(", ")}."
        end

        private def text_of(file : StoredFile) : String
          content = store.read(file.path)
          return content if content.valid_encoding? && !content.includes?('\0')

          raise ToolError.new("#{file.path} is not a text file, so edit_file cannot change it.")
        end
      end
    end
  end
end
