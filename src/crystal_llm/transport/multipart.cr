# Crystal-only transport file (no ruby_llm counterpart).
#
# ruby_llm sends file uploads through the faraday-multipart gem: a payload
# Hash that holds a `Faraday::Multipart::FilePart` (also named
# `Faraday::UploadIO`) or a `Faraday::Multipart::ParamPart` is sent as
# `multipart/form-data`. This file is the Crystal counterpart of the parts
# and of the encoding.
require "http/formdata"
require "json"
require "random/secure"

module CrystalLLM
  module Transport
    module Multipart
      # A file to upload: its content, MIME type, and file name.
      #
      #     Transport::Multipart::FilePart.new(IO::Memory.new(bytes), "image/png", "cat.png")
      #     Transport::Multipart::FilePart.new("/path/to/audio.wav", "audio/wav")
      class FilePart
        getter io : IO
        getter content_type : String
        getter original_filename : String

        def initialize(@io : IO, @content_type : String, filename : String? = nil)
          source = @io
          @original_filename = filename || (source.is_a?(File) ? File.basename(source.path) : "local.path")
        end

        # Opens the file at *path*.
        def self.new(path : String | Path, content_type : String, filename : String? = nil) : self
          new(File.open(path), content_type, filename || File.basename(path.to_s))
        end

        # The content, read from the start, so a part can be sent again.
        def read : Bytes
          source = io
          Multipart.rewind(source)
          source.getb_to_end
        end
      end

      # A form field with a content type of its own, such as a JSON part
      # sent beside a file.
      class ParamPart
        getter value : String
        getter content_type : String

        def initialize(@value : String, @content_type : String)
        end
      end

      # What a form field may hold. Arrays and Hashes are flattened the way
      # faraday-multipart does it: `image[]`, `options[size]`.
      alias Value = String | Int32 | Int64 | Float64 | Bool | Nil | FilePart | ParamPart |
                    Array(Value) | Hash(String, Value)

      # A multipart form.
      #
      #     form = Transport::Multipart::Form.new
      #     form["model"] = "gpt-transcribe"
      #     form["file"] = Transport::Multipart::FilePart.new(io, "audio/wav", "speech.wav")
      alias Form = Hash(String, Value)

      BOUNDARY_PREFIX = "-----------CrystalMultipartPost"

      # Rewinds *io*, unless it only reads forward, as a pipe does: then what
      # it still holds is sent.
      #
      # :nodoc:
      def self.rewind(io : IO) : Nil
        io.rewind
      rescue IO::Error
      end

      def self.unique_boundary : String
        "#{BOUNDARY_PREFIX}-#{Random::Secure.hex(16)}"
      end

      # Whether *value* holds a part, at any depth.
      def self.multipart?(value : Value) : Bool
        case value
        when FilePart, ParamPart then true
        when Array               then value.any? { |item| multipart?(item) }
        when Hash                then value.any? { |_, item| multipart?(item) }
        else                          false
        end
      end

      # The form a JSON object reads as, for a request whose Content-Type
      # asks for `multipart/form-data` without holding a part.
      def self.from_json(value : JSON::Any) : Value
        case raw = value.raw
        when Array then raw.map { |item| from_json(item).as(Value) }
        when Hash  then raw.transform_values { |item| from_json(item).as(Value) }
        else            raw.as(Value)
        end
      end

      # The JSON value of a form that holds no part.
      def self.to_json_any(value : Value) : JSON::Any
        case value
        when FilePart, ParamPart
          raise ArgumentError.new("A multipart part cannot be sent as JSON")
        when Array then JSON::Any.new(value.map { |item| to_json_any(item) })
        when Hash  then JSON::Any.new(value.transform_values { |item| to_json_any(item) })
        when Int32 then JSON::Any.new(value.to_i64)
        else            JSON::Any.new(value)
        end
      end

      # Encodes *form* as a `multipart/form-data` body delimited by *boundary*.
      def self.encode(form : Form, boundary : String) : Bytes
        io = IO::Memory.new
        HTTP::FormData.build(io, boundary) do |builder|
          each_part(form, nil) { |name, value| add_part(builder, name, value) }
        end
        io.to_slice
      end

      private def self.each_part(value : Value, prefix : String?, &block : String, Value ->) : Nil
        case value
        when Hash
          value.each do |key, item|
            each_part(item, prefix ? "#{prefix}[#{key}]" : key, &block)
          end
        when Array
          value.each { |item| each_part(item, "#{prefix}[]", &block) }
        else
          block.call(prefix.to_s, value)
        end
      end

      private def self.add_part(builder : HTTP::FormData::Builder, name : String, value : Value) : Nil
        case value
        when FilePart
          metadata = HTTP::FormData::FileMetadata.new(filename: value.original_filename)
          headers = HTTP::Headers{"Content-Type" => value.content_type}
          builder.file(name, IO::Memory.new(value.read), metadata, headers)
        when ParamPart
          builder.field(name, value.value, HTTP::Headers{"Content-Type" => value.content_type})
        else
          builder.field(name, value.to_s)
        end
      end
    end

    # `Faraday::UploadIO`, the older name of a file part.
    alias UploadIO = Multipart::FilePart
  end
end
