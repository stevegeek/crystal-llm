# ported from lib/ruby_llm/files/mime_type.rb @ ruby_llm 2.2.3
require "mime"

module CrystalLLM
  # :nodoc:
  module Files
    # Handles MIME types. ruby_llm delegates detection to the marcel gem; we use
    # the stdlib `MIME` module (filename → type) plus a small magic-byte sniffer
    # for the binary formats attachments care about.
    module MimeType
      extend self

      # The types marcel (ruby_llm's MIME detector) gives text and source
      # files. They come before the stdlib's `MIME`, which reads the host's
      # database: that may know no type for one, or one that does not classify
      # as text, and then the file tools would not read it.
      SOURCE_EXTENSIONS = {
        "adoc"       => "text/x-asciidoc",
        "awk"        => "text/x-awk",
        "bas"        => "text/x-basic",
        "c"          => "text/x-c++src",
        "cc"         => "text/x-c++src",
        "cfg"        => "text/x-config",
        "clj"        => "text/x-clojure",
        "coffee"     => "text/x-coffeescript",
        "conf"       => "text/x-config",
        "cpp"        => "text/x-c++src",
        "cs"         => "text/x-csharp",
        "d"          => "text/x-d",
        "diff"       => "text/x-diff",
        "erl"        => "text/x-erlang",
        "f90"        => "text/x-fortran",
        "go"         => "text/x-go",
        "groovy"     => "text/x-groovy",
        "h"          => "text/x-c++hdr",
        "haml"       => "text/x-haml",
        "hpp"        => "text/x-c++hdr",
        "hs"         => "text/x-haskell",
        "ini"        => "text/x-ini",
        "java"       => "text/x-java-source",
        "jl"         => "text/x-common-lisp",
        "less"       => "text/x-less",
        "lisp"       => "text/x-common-lisp",
        "log"        => "text/x-log",
        "lua"        => "text/x-lua",
        "markdown"   => "text/markdown",
        "md"         => "text/markdown",
        "ml"         => "text/x-ml",
        "mli"        => "text/x-ocaml",
        "pas"        => "text/x-pascal",
        "patch"      => "text/x-diff",
        "php"        => "text/x-php",
        "pl"         => "text/x-perl",
        "pm"         => "text/x-perl",
        "properties" => "text/x-java-properties",
        "py"         => "text/x-python",
        "r"          => "text/x-rsrc",
        "rb"         => "text/x-ruby",
        "rst"        => "text/x-rst",
        "sass"       => "text/x-sass",
        "scala"      => "text/x-scala",
        "scss"       => "text/x-scss",
        "sed"        => "text/x-sed",
        "sh"         => "application/x-sh",
        "sql"        => "application/sql",
        "tcl"        => "text/x-tcl",
        "tsv"        => "text/tab-separated-values",
        "v"          => "text/x-verilog",
        "vb"         => "text/x-vbdotnet",
        "vhdl"       => "text/x-vhdl",
        "yaml"       => "text/x-yaml",
        "yml"        => "text/x-yaml",
      }

      def for(bytes : Bytes? = nil, name : String? = nil, declared_type : String? = nil) : String
        if bytes && (sniffed = sniff(bytes))
          return sniffed
        end
        if name && (known = SOURCE_EXTENSIONS[extension(name)]?)
          return known
        end
        if name && (from_name = ::MIME.from_filename?(name))
          return from_name
        end
        declared_type || "application/octet-stream"
      end

      # The lowercased extension (without the leading dot), or "" when absent.
      private def extension(name : String) : String
        ext = ::File.extname(name)
        ext.empty? ? "" : ext[1..].downcase
      end

      def image?(type : String) : Bool
        type.starts_with?("image/")
      end

      def video?(type : String) : Bool
        type.starts_with?("video/")
      end

      def audio?(type : String) : Bool
        type.starts_with?("audio/")
      end

      def pdf?(type : String) : Bool
        type == "application/pdf"
      end

      def document?(type : String) : Bool
        return false if pdf?(type) || text?(type)

        DOCUMENT_MIME_TYPES.includes?(type) ||
          DOCUMENT_MIME_PREFIXES.any? { |prefix| type.starts_with?(prefix) }
      end

      def text?(type : String) : Bool
        type.starts_with?("text/") ||
          TEXT_SUFFIXES.any? { |suffix| type.ends_with?(suffix) } ||
          NON_TEXT_PREFIX_TEXT_MIME_TYPES.includes?(type)
      end

      # Sniffs a handful of common binary formats from their leading bytes.
      private def sniff(bytes : Bytes) : String?
        return "image/png" if starts_with?(bytes, Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        return "image/jpeg" if starts_with?(bytes, Bytes[0xFF, 0xD8, 0xFF])
        return "image/gif" if starts_with?(bytes, "GIF87a".to_slice) || starts_with?(bytes, "GIF89a".to_slice)
        return "application/pdf" if starts_with?(bytes, "%PDF".to_slice)
        if starts_with?(bytes, "RIFF".to_slice) && bytes.size >= 12 && bytes[8, 4] == "WEBP".to_slice
          return "image/webp"
        end

        nil
      end

      private def starts_with?(bytes : Bytes, prefix : Bytes) : Bool
        bytes.size >= prefix.size && bytes[0, prefix.size] == prefix
      end

      # MIME types with a text/ prefix-like structured suffix that should be text.
      TEXT_SUFFIXES = ["+json", "+xml", "+html", "+yaml", "+csv", "+plain", "+javascript", "+svg"]

      # MIME types that don't have a text/ prefix but should be treated as text.
      NON_TEXT_PREFIX_TEXT_MIME_TYPES = [
        "application/json",
        "application/xml",
        "application/javascript",
        "application/ecmascript",
        "application/rtf",
        "application/sql",
        "application/x-sh",
        "application/x-csh",
        "application/x-httpd-php",
        "application/sdp",
        "application/sparql-query",
        "application/graphql",
        "application/yang",
        "application/mbox",
        "application/x-tex",
        "application/x-latex",
        "application/x-perl",
        "application/x-python",
        "application/x-tcl",
        "application/pgp-signature",
        "application/pgp-keys",
        "application/vnd.coffeescript",
        "application/vnd.dart",
        "application/vnd.oai.openapi",
        "application/vnd.zul",
        "application/x-yaml",
        "application/yaml",
        "application/toml",
      ]

      DOCUMENT_MIME_TYPES = [
        "application/msword",
        "application/rtf",
        "application/vnd.apple.keynote",
        "application/vnd.apple.numbers",
        "application/vnd.apple.pages",
        "application/vnd.google-apps.document",
        "application/vnd.google-apps.presentation",
        "application/vnd.google-apps.spreadsheet",
        "application/vnd.ms-excel",
        "application/vnd.ms-powerpoint",
      ]

      DOCUMENT_MIME_PREFIXES = [
        "application/vnd.openxmlformats-officedocument.",
        "application/vnd.oasis.opendocument.",
      ]
    end
  end
end
