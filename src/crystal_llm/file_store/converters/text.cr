# ported from lib/ruby_llm/file_store/converters/text.rb @ ruby_llm 2.2.3
module CrystalLLM
  class FileStore
    module Converters
      # Reads a file as UTF-8 text, as it is. Text files are read without
      # registering anything; register it for other types that hold plain
      # text:
      #
      #     config.file_converters["application/x-subrip"] = CrystalLLM::FileStore::Converters::Text
      #
      # ruby_llm's module of functions is a converter class here whose class
      # methods are those functions.
      class Text < Base
        # Returns the content of *attachment* as UTF-8 text.
        def self.call(attachment : Attachment) : String
          attachment.content.to_s.scrub
        end

        # Returns true: it reads files here, for free.
        def self.local? : Bool
          true
        end

        # :ditto:
        def call(attachment : Attachment) : String?
          Text.call(attachment)
        end

        # :ditto:
        def local? : Bool
          true
        end
      end
    end
  end
end
