# ported from lib/ruby_llm/file_store/converters.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    # Converters turn files into text the model can read and search. A
    # converter answers `call` with an Attachment and returns the file's
    # text, or nil when it cannot read that file, so the next converter gets
    # a turn. `FileStore#text` tries the converters in
    # `Configuration#file_converters` first, then reads text files,
    # including source code, CSV, JSON, and Markdown, as they are.
    #
    # `Converters::Office` reads Word, Excel, and PowerPoint files without
    # any setup. The OCR converter reads PDFs, scans, and photos with
    # `CrystalLLM.ocr`. It costs a request per file, so it only runs where
    # you register it. `Converters::Text` reads a file as it is, for other
    # types that hold plain text.
    #
    # A converter whose `local?` is true reads files on this machine for
    # free, so a chat runs it as soon as it keeps an attachment, while it
    # prepares the request, so keep it fast, and `search_files` finds the
    # text without a `read_file` first. The others wait for `read_file`, or
    # for a request that must send as text a file the provider cannot take.
    #
    #     CrystalLLM.configure do |config|
    #       config.file_converters["image/*"] = CrystalLLM::FileStore::Converters::OCR.new
    #       config.file_converters["application/pdf"] = CrystalLLM::FileStore::Converters::OCR.new
    #       config.file_converters["application/x-subrip"] = CrystalLLM::FileStore::Converters::Text
    #       config.file_converters["application/vnd.oasis.opendocument.text"] = ->(file : CrystalLLM::Attachment) { OdtText.call(file.content) }
    #     end
    #
    # Divergences from ruby_llm, where a converter is any object that
    # answers `call`:
    # - A converter is a `Converters::Base` (subclass it and define `call`,
    #   and `local?` to return true for a local one), a Proc that takes an
    #   Attachment, or `Converters::Text` / `Converters::Office` themselves.
    #   A Proc's result counts when it is a String, as upstream.
    #   `Converters::Block.new(local: true) { |file| ... }` is a local one
    #   built from a block.
    # - `Configuration#file_converters` is a `Converters::Registry`, a Hash
    #   of MIME type patterns to converters that takes those forms.
    module Converters
      # A converter: `call` returns the text of an attachment, or nil to
      # pass it on.
      abstract class Base
        # Returns the text of *attachment*, or nil when this converter
        # cannot read it.
        abstract def call(attachment : Attachment) : String?

        # Returns whether this converter reads files on this machine for
        # free. Default: false.
        def local? : Bool
          false
        end
      end

      # A converter that runs a block or Proc. Its value counts when it is a
      # String.
      #
      #     CrystalLLM::FileStore::Converters::Block.new(local: true) { |file| file.content.to_s.upcase }
      class Block < Base
        @block : Proc(Attachment, String?)

        def initialize(block : Proc, *, @local : Bool = false)
          @block = Proc(Attachment, String?).new do |attachment|
            text = block.call(attachment)
            text.is_a?(String) ? text.as(String?) : nil
          end
        end

        def self.new(*, local : Bool = false, &block : Attachment -> T) forall T
          new(block, local: local)
        end

        def call(attachment : Attachment) : String?
          @block.call(attachment)
        end

        def local? : Bool
          @local
        end
      end

      # The converters registered for MIME types: a type such as
      # "application/pdf", a family such as "image/*", or "*/*" for every
      # type, each with one converter or several, tried in order.
      class Registry
        def initialize
          @entries = {} of String => Array(Base)
        end

        # Registers *converter* for the types *pattern* names, replacing
        # what was registered for it.
        def []=(pattern : String | Symbol, converter) : Array(Base)
          @entries[pattern.to_s] = Registry.converters(converter)
        end

        # Returns the converters registered for *pattern*, or nil.
        def []?(pattern : String | Symbol) : Array(Base)?
          @entries[pattern.to_s]?
        end

        # Returns the converters registered for *pattern*. Raises KeyError
        # when there are none.
        def [](pattern : String | Symbol) : Array(Base)
          @entries[pattern.to_s]
        end

        # Returns whether converters are registered for *pattern*.
        def has_key?(pattern : String | Symbol) : Bool
          @entries.has_key?(pattern.to_s)
        end

        # Removes the converters registered for *pattern* and returns them.
        def delete(pattern : String | Symbol) : Array(Base)?
          @entries.delete(pattern.to_s)
        end

        # Yields each pattern with its converters, in registration order.
        def each(& : String, Array(Base) ->) : Nil
          @entries.each { |pattern, converters| yield pattern, converters }
        end

        def size : Int32
          @entries.size
        end

        def empty? : Bool
          @entries.empty?
        end

        def clear : self
          @entries.clear
          self
        end

        def to_h : Hash(String, Array(Base))
          @entries.dup
        end

        # A copy with its own table, so registering on it leaves this one
        # alone.
        def dup : Registry
          copy = Registry.new
          @entries.each { |pattern, converters| copy[pattern] = converters.dup }
          copy
        end

        # Builds a registry from a Hash or NamedTuple of patterns to
        # converters.
        #
        # :nodoc:
        def self.from(converters : Hash | NamedTuple) : Registry
          registry = Registry.new
          converters.each { |pattern, converter| registry[pattern.to_s] = converter }
          registry
        end

        # :nodoc:
        def self.converters(converters : Array) : Array(Base)
          converters.flat_map { |converter| Registry.converters(converter) }
        end

        # :nodoc:
        def self.converters(converter : Base) : Array(Base)
          [converter] of Base
        end

        # :nodoc:
        def self.converters(converter : Text.class) : Array(Base)
          [Text.new] of Base
        end

        # :nodoc:
        def self.converters(converter : Office.class) : Array(Base)
          [Office.new] of Base
        end

        # :nodoc:
        def self.converters(converter : Proc) : Array(Base)
          [Block.new(converter)] of Base
        end
      end

      # Returns the text the first converter for *attachment* makes of it,
      # or nil when none can read it. With `local: true`, stops at the first
      # converter that does not run on this machine for free, so one that
      # may cost money, or that was registered to go first, is never passed
      # over.
      #
      # :nodoc:
      def self.convert(attachment : Attachment, *, config : Configuration = CrystalLLM.config,
                       local : Bool = false) : String?
        converters = for_type(attachment.mime_type, config: config)
        converters = converters.take_while { |converter| local?(converter) } if local
        converters.each do |converter|
          text = converter.call(attachment)
          next unless text

          text = text.scrub
          return text unless text.strip.empty?
        end
        nil
      end

      # Returns the converters for files of *type*, in the order they are
      # tried: exact types before wildcards, then the built-in ones.
      #
      # :nodoc:
      def self.for_type(type : String, *, config : Configuration = CrystalLLM.config) : Array(Base)
        exact = [] of Base
        wildcards = [] of Base
        config.file_converters.each do |pattern, converters|
          next unless matches?(pattern, type)

          (pattern.ends_with?('*') ? wildcards : exact).concat(converters)
        end
        exact + wildcards + built_in(type)
      end

      # Returns whether *converter* reads files on this machine for free.
      #
      # :nodoc:
      def self.local?(converter : Base) : Bool
        converter.local? == true
      end

      private def self.matches?(pattern : String, type : String) : Bool
        return true if pattern == "*/*"
        return type.starts_with?(pattern.rchop('*')) if pattern.ends_with?("/*")

        pattern == type
      end

      private def self.built_in(type : String) : Array(Base)
        return [Text.new] of Base if Files::MimeType.text?(type)

        Office::TYPES.has_key?(type) ? [Office.new] of Base : [] of Base
      end
    end
  end
end

require "./converters/text"
require "./converters/ocr"
require "./converters/office"
