# ported from lib/ruby_llm/file_store/tools/search.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # The `search_files` tool: lines matching a regular expression across
      # the text of the chat's files, or the files that have one, like grep.
      #
      # Regular expressions are PCRE2's (Ruby's are Onigmo's). A match that
      # runs past PCRE2's match limit stops the search as ruby_llm's
      # `Regexp.timeout` does.
      #
      # :nodoc:
      class Search < Base
        MAX_MATCHES    =    100
        MAX_CHARACTERS = 20_000
        MAX_CONTEXT    =     10
        MAX_LINE       =    300
        MAX_FILE_SIZE  = 50 * 1024 * 1024
        MAX_SECONDS    = 10

        # The limits a search keeps to. Specs lower them.
        class_property max_matches : Int32 = MAX_MATCHES
        class_property max_characters : Int32 = MAX_CHARACTERS
        class_property max_context : Int32 = MAX_CONTEXT
        class_property max_seconds : Int32 = MAX_SECONDS

        def self.tool_name : String
          "search_files"
        end

        def description : String?
          "Searches the text of the files for lines matching a regular expression, like grep, and returns " \
          "path:line: text. Start with files_only to see which files match, then read them with read_file. " \
          "Files whose text read_file has not extracted yet are skipped and named."
        end

        def parameters_schema : Hash(String, JSON::Any)?
          schema({
            "type"       => "object",
            "properties" => {
              "query"          => {"type" => "string", "description" => "A regular expression, or plain words"},
              "path"           => {"type" => %w[string null], "description" => "A file or folder to search"},
              "glob"           => {"type" => %w[string null], "description" => "Only files matching this, like *.md"},
              "context"        => {"type" => %w[integer null], "description" => "Lines to show around each match"},
              "case_sensitive" => {"type" => %w[boolean null], "description" => "Match case. Default: false"},
              "files_only"     => {"type" => %w[boolean null], "description" => "Return only the matching paths"},
            },
            "required"             => %w[query],
            "additionalProperties" => false,
          })
        end

        def execute(query : String, path : String? = nil, glob : String? = nil, context : Int64? = nil,
                    case_sensitive : Bool? = false, files_only : Bool? = false)
          guarded do
            pattern = pattern_for(query, case_sensitive == true)
            glob = nil if glob.to_s.strip.empty?
            files = scope(path, glob)
            next "No files match #{glob}." if files.empty? && glob

            lines = (context || 0_i64).clamp(0_i64, Search.max_context.to_i64).to_i
            Run.new(pattern, context: lines, files_only: files_only == true)
              .call(files) { |file| searchable_text(file) }
              .report(query)
          end
        end

        private def scope(path : String?, glob : String?) : Array(StoredFile)
          folder = folder_for(path)
          files = folder ? files_at(folder) : store.list
          return files unless glob

          files.select { |file| FileStore.match?(file.path, glob, inside: folder) }
        end

        private def files_at(folder : String) : Array(StoredFile)
          file = store[folder]
          files = file ? [file] : store.list(folder)
          raise ToolError.new("There is no file or folder at #{folder}.") if files.empty?

          files
        end

        private def pattern_for(query : String, case_sensitive : Bool) : Regex
          raise ToolError.new("query is empty.") if query.strip.empty?

          options = case_sensitive ? Regex::Options::None : Regex::Options::IGNORE_CASE
          begin
            Regex.new(query, options)
          rescue ArgumentError
            Regex.new(Regex.escape(query), options)
          end
        end

        # Converters can cost money, like OCR, so search reads only text
        # files and conversions already made.
        private def searchable_text(file : StoredFile) : String | Symbol | Nil
          return "" if file.byte_size.zero?
          return if file.byte_size > MAX_FILE_SIZE

          cached = store.cached_text(file)
          return cached if cached
          return Converters::Text.call(store.attachment(file.path, file: file)) if file.text?

          :unextracted unless Converters.for_type(file.content_type, config: config).empty?
        end

        # One search: walks the files, collects what it shows, and stops at
        # its limits.
        #
        # :nodoc:
        class Run
          @lines = [] of String
          @size = 0
          @matches = 0
          @skipped = {:none => [] of String, :unextracted => [] of String}
          @stopped : Symbol? = nil
          @deadline : Time::Instant

          def initialize(@pattern : Regex, *, @context : Int32, @files_only : Bool)
            @deadline = Time.instant + Search.max_seconds.seconds
          end

          def call(files : Array(StoredFile), & : StoredFile -> String | Symbol | Nil) : self
            files.each do |file|
              break if @stopped

              text = yield file
              unless text.is_a?(String)
                @skipped[text.is_a?(Symbol) ? text : :none] << file.path
                next
              end

              search(file.path, text.lines(chomp: false))
            end
            self
          rescue Regex::Error
            raise Base::ToolError.new("The regular expression took too long. Use a simpler one.")
          end

          def report(query : String) : String
            lines = @lines.empty? ? ["No lines match #{query}."] : @lines.dup
            lines << notice if @stopped
            unextracted = @skipped[:unextracted]
            unless unextracted.empty?
              lines << "[Not searched, text not extracted yet: #{unextracted.join(", ")}. " \
                       "read_file extracts #{unextracted.size == 1 ? "it" : "them"}.]"
            end
            none = @skipped[:none]
            lines << "[Not searched, no text: #{none.join(", ")}]" unless none.empty?
            lines.join("\n")
          end

          private def search(path : String, lines : Array(String)) : Bool?
            matched = [] of Int32
            lines.each_with_index do |line, index|
              if late?
                stop(:time)
                return show_matches(path, lines, matched, index)
              end
              line = lines[index] = line.sub("\r\n", "\n") if line.ends_with?("\r\n")
              next unless @pattern.matches?(line)
              return show([path]) if @files_only

              matched << index
            end
            show_matches(path, lines, matched)
          end

          private def show_matches(path : String, lines : Array(String), matched : Array(Int32),
                                   scanned : Int32 = lines.size) : Bool
            hits = matched.to_set
            windows(matched, scanned).each_with_index.all? do |(first, last), index|
              (index.zero? || @context.zero? || show(["--"], match: false)) &&
                (first..last).all? do |number|
                  mark = hits.includes?(number) ? ':' : '-'
                  show(["#{path}#{mark}#{number + 1}#{mark} #{clean(lines[number])}"], match: mark == ':')
                end
            end
          end

          private def windows(matched : Array(Int32), size : Int32) : Array(Array(Int32))
            windows = [] of Array(Int32)
            matched.each do |index|
              first = Math.max(index - @context, 0)
              last = Math.min(index + @context, size - 1)
              if !windows.empty? && first <= windows.last[1] + 1
                windows.last[1] = last
                next
              end

              windows << [first, last]
            end
            windows
          end

          private def show(lines : Array(String), match : Bool = true) : Bool?
            text = lines.join("\n")
            return stop(:size) if @size + text.size > Search.max_characters && !@lines.empty?
            return stop(:size) if match && @matches >= Search.max_matches

            @lines.concat(lines)
            @size += text.size + 1
            @matches += 1 if match
            true
          end

          private def clean(line : String) : String
            line.chomp.strip[0, MAX_LINE]
          end

          private def late? : Bool
            Time.instant > @deadline
          end

          private def stop(reason : Symbol) : Nil
            @stopped ||= reason
            nil
          end

          private def notice : String
            if @stopped == :time
              "[The search took too long and stopped. Narrow it with path or glob.]"
            else
              "[More matches. Narrow the query, path, or glob.]"
            end
          end
        end
      end
    end
  end
end
