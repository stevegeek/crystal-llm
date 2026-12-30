# ported from lib/ruby_llm/chat/file_references.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Chat
    # What `Chat#with_file_store` changes in a conversation. Every attachment
    # is kept in the chat's FileStore, and each request shows it in full only
    # while it is new: on the latest question, and on `read_file` results
    # since then. Before that, and on other tools' results, the model sees
    # one line naming the file, and reads it again with the file tools. A
    # tool result longer than the inline limit is saved as a file, and the
    # model gets its start and the path. An attachment the provider cannot
    # take, such as a Word file, goes as the text the store's converters read
    # from it, or as that line when none can. An attachment a converter on
    # this machine reads for free has its text extracted when it is kept, so
    # `search_files` finds it at once.
    #
    # Not ported: ruby_llm's `DEFAULT_STORE` and the `store_lambda:` form of
    # `validate`, which stand for the store a persisted chat picks in the
    # Rails integration.
    #
    # :nodoc:
    class FileReferences
      INLINE_LIMIT = 10_000
      PREVIEW      =  2_000
      SPILLED      = /\n\n\[This result has \d+ characters, so only the start is shown\. All of it is in (\S+): read more with read_file, or search it with search_files\.\]\z/
      READ_TOOL    = "read_file"

      # What `with_file_store` takes as the store: a FileStore, a folder
      # path, or `:memory`.
      alias StoreArgument = FileStore | String | Path | Symbol

      # The characters a tool result may have and still go whole, or false.
      getter inline_limit : Int32 | Bool
      getter tools : Array(String)
      getter store : FileStore

      # Raises ArgumentError for a store, limit, or tools `with_file_store`
      # does not take.
      def self.validate(store : StoreArgument, *, inline_limit : Int | Bool,
                        tools = FileStore::Tools::DEFAULT) : Nil
        if store.is_a?(Symbol) && store != :memory
          raise ArgumentError.new("with_file_store takes a folder path, :memory, a CrystalLLM::FileStore, or nil, " \
                                  "got #{store.inspect}")
        end
        FileStore::Tools.names(tools)
        return if inline_limit == false || (inline_limit.is_a?(Int) && inline_limit > 0)

        raise ArgumentError.new("inline_limit: takes a positive number of characters or false")
      end

      # Returns the path of the file holding the whole result whose start
      # is *content*, or nil when the result was sent whole.
      def self.spilled_path(content : String?) : String?
        content.try(&.match(SPILLED)).try(&.[1])
      end

      def self.resolve(store : StoreArgument) : FileStore
        case store
        in FileStore    then store
        in String, Path then FileStore::Directory.new(store)
        in Symbol       then FileStore::Memory.new
        end
      end

      @stored : Hash(Attachment, StoredFile)
      @described : Hash(Attachment, Bool)

      def initialize(*, store : FileStore, inline_limit : Int | Bool, written : Proc(StoredFile, Nil),
                     tools = FileStore::Tools::DEFAULT, config : Proc(Configuration) = -> { CrystalLLM.config })
        @store = store
        @config = config
        @inline_limit = inline_limit.is_a?(Int) ? inline_limit.to_i32 : inline_limit
        @tools = FileStore::Tools.names(tools)
        @written = written
        @stored = ({} of Attachment => StoredFile).compare_by_identity
        @described = ({} of Attachment => Bool).compare_by_identity
      end

      def view(list : Array(Message)) : Array(Message)
        current = list.rindex { |message| message.role == "user" } || 0
        reads = read_paths(list)
        list.map_with_index do |message, index|
          message.attachments.empty? ? message : view_message(message, current: index >= current, reads: reads)
        end
      end

      def spill(tool : Tool?, tool_call : ToolCall, content : String) : String
        limit = tool.try(&.inline_limit)
        limit = @inline_limit if limit.nil?
        return content unless limit.is_a?(Int32) && content.size > limit

        text, extension = readable(content)
        file = write("results/#{safe_name(tool_call.name)}-#{safe_id(tool_call.id)}.#{extension}", text)
        start_of_result(content, text, file)
      rescue error : Exception
        CrystalLLM.logger.warn { "Could not save a long tool result in the chat's files: #{error.class}" }
        content
      end

      def store_attachment(attachment : Attachment) : StoredFile
        @stored[attachment] ||= store.store_attachment(attachment) do |file|
          @written.call(file)
          extract(file)
        end
      end

      def describe(attachment : Attachment, config : Configuration = CrystalLLM.config) : Attachment
        file = store_attachment(attachment)
        replacement = as_text(file, config) || reference(file.path, file)
        @described[replacement] = true
        replacement
      end

      # Records a read for each text attachment in *list*, the messages a
      # request sent, that went as itself and matches the file in the store.
      # Anything else the provider got for it, a reference, converted text,
      # or an upload, is a new object that was never stored here.
      def record_shown(list : Array(Message)) : Nil
        list.each do |message|
          message.attachments.each do |attachment|
            file = @stored[attachment]?
            record_read(attachment, file) if file && attachment.text?
          end
        end
      rescue error : Exception
        CrystalLLM.logger.warn { "Could not record the files a request showed: #{error.class}" }
      end

      # Returns the StoredFiles of the attachments on *list*, the chat's
      # messages, as they are now, keeping any not kept yet. Leaves out
      # `read_file` results: they show a file to whoever read it, and a store
      # with an owner may not show that file to this one.
      def attached_files(list : Array(Message)) : Array(StoredFile)
        reads = read_paths(list)
        list.reject { |message| message.role == "tool" && reads.has_key?(message.tool_call_id.to_s) }
          .flat_map(&.attachments)
          .compact_map { |attachment| attached_file(attachment) }
          .uniq(&.path)
      end

      # Removes the replacements `describe` made from *replacements*, a
      # chat's memo, so another store or limit describes them again.
      def forget(replacements : Hash(Attachment, Attachment?)) : Nil
        replacements.reject! { |_attachment, replacement| !replacement.nil? && @described.has_key?(replacement) }
      end

      private def attached_file(attachment : Attachment) : StoredFile?
        store[store_attachment(attachment).path] unless attachment.provider_file?
      rescue error : Exception
        CrystalLLM.logger.warn { "Could not keep an attachment in the chat's files: #{error.class}" }
        nil
      end

      private def record_read(attachment : Attachment, file : StoredFile) : Nil
        seen = FileStore.digest(attachment.content.to_s)
        current = store[file.path]
        return unless current && seen == (current.digest || FileStore.digest(store.read(current.path)))

        store.record_read(current.path, seen) unless store.read_digest(current.path) == seen
      end

      private def extract(file : StoredFile) : Nil
        store.text_with_digest(file, config: @config.call, local: true) unless file.text?
      rescue error : Exception
        CrystalLLM.logger.warn { "Could not extract the text of #{file.path}: #{error.class}" }
      end

      private def view_message(message : Message, *, current : Bool, reads : Hash(String, String)) : Message
        read = message.tool_result? ? reads[message.tool_call_id.to_s]? : nil
        shown = current && (!message.tool_result? || !read.nil?)
        attachments = message.attachments.map { |attachment| view_of(attachment, shown: shown, read: read) }
        same = attachments.zip(message.attachments).all? { |(viewed, original)| viewed.same?(original) }
        same ? message : message.with_attachments(attachments)
      end

      private def view_of(attachment : Attachment, *, shown : Bool, read : String?) : Attachment
        return attachment if attachment.provider_file?
        return(shown ? attachment : reference(read, nil)) if read

        file = store_attachment(attachment)
        return reference(file.path, file) unless shown

        too_long?(attachment) ? start_of(attachment, file) : attachment
      rescue error : Exception
        CrystalLLM.logger.warn { "Could not keep an attachment in the chat's files: #{error.class}" }
        attachment
      end

      # A failed result stays an error, so a tool sequence still stops after
      # it.
      private def start_of_result(content : String, text : String, file : StoredFile) : String
        error = Message.tool_error_text(content)
        start = "#{(error || text)[0, PREVIEW]}\n\n[This result has #{text.size} characters, so only the start is " \
                "shown. All of it is in #{file.path}: read more with read_file, or search it with search_files.]"
        error ? {"error" => start}.to_json : start
      end

      private def too_long?(attachment : Attachment) : Bool
        limit = @inline_limit
        limit.is_a?(Int32) && attachment.text? && attachment.content.to_s.size > limit
      end

      private def start_of(attachment : Attachment, file : StoredFile) : Attachment
        text_attachment(file, attachment.content.to_s)
      end

      private def as_text(file : StoredFile, config : Configuration) : Attachment?
        text = store.text(file.path, config: config)
        return if text.nil? || text.strip.empty?

        text_attachment(file, text)
      rescue error : Exception
        CrystalLLM.logger.warn { "Could not read #{file.path} as text: #{error.class}" }
        nil
      end

      private def text_attachment(file : StoredFile, text : String) : Attachment
        limit = @inline_limit
        partial = false
        if limit.is_a?(Int32) && text.size > limit
          partial = true
          text = "#{text[0, limit]}\n\n[#{file.path} has #{text.size} characters, so only the start " \
                 "is shown, and you have not seen the rest. Read more with read_file, or search it with search_files.]"
        end
        attachment = Attachment.new(IO::Memory.new("#{file.path}, read as text:\n\n#{text}"),
          filename: "#{File.basename(file.path)}.txt")
        partial ? attachment.mark_partial : attachment
      end

      private def reference(path : String, file : StoredFile?) : Attachment
        text = if file
                 "#{path} (#{file.content_type}, #{file.human_size}) is in this chat's files and not shown " \
                 "here. Open it with read_file, or search it with search_files."
               else
                 "#{path} was shown here. Open it again with read_file to see it."
               end
        Attachment.new(IO::Memory.new(text), filename: "#{File.basename(path)}.txt")
      end

      # Returns the path each `read_file` call asked for, by call id.
      private def read_paths(list : Array(Message)) : Hash(String, String)
        paths = {} of String => String
        list.each do |message|
          message.tool_calls.each do |call|
            paths[call.id.to_s] = read_path(call) if call.name == READ_TOOL
          end
        end
        paths
      end

      private def read_path(call : ToolCall) : String
        value = call.arguments["path"]?
        path = value.nil? ? "" : (value.as_s? || value.to_s)
        path.empty? ? "the file" : path
      end

      private def write(path : String, content : String) : StoredFile
        file = store.write(path, content)
        @written.call(file)
        file
      end

      private def readable(content : String) : {String, String}
        stripped = content.lstrip
        return {content, "txt"} unless stripped.starts_with?('{') || stripped.starts_with?('[')

        {JSON.parse(content).to_pretty_json, "json"}
      rescue JSON::ParseException
        {content, "txt"}
      end

      private def safe_name(name : String) : String
        name.gsub(/[^A-Za-z0-9_-]/, "_")[0, 64]
      end

      private def safe_id(id : String?) : String
        id = id.to_s.gsub(/[^A-Za-z0-9]/, "")
        id.size > 8 ? id[-8..] : id
      end
    end
  end
end
