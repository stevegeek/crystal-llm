# ported from lib/ruby_llm/chat/file_references.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Chat
    # What `Chat#with_file_store` changes in a conversation. A tool result
    # longer than the inline limit is saved as a file, and the model gets its
    # start and the path.
    #
    # TODO(2.0 port): needs FileStore (file_store.rb, file_store/*) — only
    # what stands alone is here: the limits and `spilled_path`. ruby_llm's
    # FileReferences is built with `store:`, `inline_limit:`, `tools:`,
    # `written:`, and `config:`, and Chat calls on it: `validate` and
    # `resolve` (the `store` argument of `with_file_store`), `view(list)`
    # (each request shows an attachment in full only while it is new, and a
    # one-line reference to the stored file after that), `spill(tool,
    # tool_call, content)` (saves a result longer than the inline limit under
    # "results/" and returns its start and the path, in the wording
    # `SPILLED` reads back), `describe(attachment, config:)` (the text of an
    # attachment the provider cannot take), `record_shown(list)`,
    # `attached_files(list)`, `store_attachment`, and `forget(replacements)`.
    #
    # :nodoc:
    class FileReferences
      INLINE_LIMIT = 10_000
      PREVIEW      =  2_000
      SPILLED      = /\n\n\[This result has \d+ characters, so only the start is shown\. All of it is in (\S+): read more with read_file, or search it with search_files\.\]\z/
      READ_TOOL    = "read_file"

      # Returns the path of the file holding the whole result whose start
      # is *content*, or nil when the result was sent whole.
      def self.spilled_path(content : String?) : String?
        content.try(&.match(SPILLED)).try(&.[1])
      end
    end
  end
end
