# ported from lib/ruby_llm/code_execution/input_names.rb @ ruby_llm 2.3.0
module CrystalLLM
  class CodeExecution < Tool
    # Names the conversation's files under `attachments/` in the order they
    # arrived. The newest file of a name keeps it, as it would on a disk,
    # and the file that held it moves to a numbered name once and stays
    # there, so a name the model was told never points at another earlier
    # file. Names compare without case, for the filesystems that do, and
    # files with equal content share one.
    #
    # :nodoc:
    class InputNames
      # Files that moved from one name to another.
      record Move, files : Array(Attachment), from : String, to : String

      # Returns each named attachment's name, by identity.
      getter names : Hash(Attachment, String)

      def initialize
        @names = ({} of Attachment => String).compare_by_identity
        @holders = {} of String => {String, Array(Attachment)}
        @folders = Set(String).new
      end

      # Names *attachment* and returns the moves that made room for it.
      def add(attachment : Attachment) : Array(Move)
        return [] of Move if attachment.provider_file? || @names.has_key?(attachment)

        name = Workspace.filename(attachment.filename)
        moves = clear_folders(name)
        holder = @holders[name.downcase]?
        if holder && holder[1].first.content == attachment.content
          hold(holder[0], holder[1] << attachment)
        else
          hold(name, [attachment])
          moves << relocate(holder) if holder
        end
        moves
      end

      private def hold(name : String, files : Array(Attachment)) : Nil
        @holders[name.downcase] = {name, files}
        files.each { |file| @names[file] = name }
      end

      private def relocate(holder : {String, Array(Attachment)}) : Move
        from, files = holder
        to = numbered_name(original_name(files)) do |candidate|
          !@holders.has_key?(candidate.downcase) && !@folders.includes?(candidate.downcase)
        end
        hold(to, files)
        Move.new(files, from, to)
      end

      # A numbered file gives way to a folder another input needs.
      private def clear_folders(name : String) : Array(Move)
        parts = name.downcase.split('/')
        folders = (1...parts.size).map { |size| parts.first(size).join('/') }
        @folders.concat(folders)
        folders.compact_map do |folder|
          holder = @holders[folder]?
          next if holder.nil? || holder[0] == original_name(holder[1])

          @holders.delete(folder)
          relocate(holder)
        end
      end

      private def original_name(files : Array(Attachment)) : String
        Workspace.filename(files.first.filename)
      end

      # The first of `stem-2.ext`, `stem-3.ext`, ... the block accepts.
      private def numbered_name(name : String, & : String -> Bool) : String
        extension = Workspace.extname(name)
        stem = name.rchop(extension)
        number = 2
        loop do
          candidate = "#{stem}-#{number}#{extension}"
          return candidate if yield candidate

          number += 1
        end
      end
    end
  end
end
