# TODO(2.0 port): TEMPORARY FILE. Each declaration below goes away when the
# file named beside it is ported; `spec_legacy/` empty means this file is gone.
#
# Provider and Protocol are ported, and their signatures name types that are
# ported in later stages: Tool, the standalone operation results, and the
# batch result. This file declares the least of each that Protocol itself
# reads, so the base compiles and can be specified. Everything here is
# reopenable: the real file REPLACES the declaration (delete it here in the
# same change), keeping the members listed, which Protocol relies on.
require "json"

module CrystalLLM
  # TODO(2.0 port): needs Tool (tool.rb). Protocol reads `name`, `namespace`,
  # and `qualified_name`, and wraps a namespaced tool in `Tool::Flattened`,
  # which answers as the tool under its qualified name and without a
  # namespace (ruby_llm: a SimpleDelegator, so it must also forward the rest
  # of the tool's surface to the tool it wraps).
  class Tool
    # The name the model calls the tool by.
    def name : String
      Support::Utils.underscore(self.class.name.split("::").last).sub(/_tool\z/, "")
    end

    # The namespace the tool is grouped under, or nil.
    def namespace : String?
      nil
    end

    def qualified_name : String
      (namespace = self.namespace) ? "#{namespace}_#{name}" : name
    end

    class Flattened < Tool
      getter tool : Tool

      def initialize(@tool : Tool)
      end

      def self.wrap(tool : Tool) : Tool
        new(tool)
      end

      def name : String
        @tool.qualified_name
      end

      def namespace : String?
        nil
      end

      def qualified_name : String
        name
      end
    end
  end

  # TODO(2.0 port): needs Context (context.rb). UploadedFile reads `config`.
  class Context
    getter config : Configuration

    def initialize(@config : Configuration)
    end
  end

  # TODO(2.0 port): needs Embedding (embedding.rb). Protocol reads `vectors`.
  class Embedding
    include Accounting::Usage::Result

    getter vectors : Array(Float64) | Array(Array(Float64))
    getter model : String?

    def initialize(*, @vectors : Array(Float64) | Array(Array(Float64)), @model : String?)
    end
  end

  # TODO(2.0 port): needs Moderation (moderation.rb).
  class Moderation
    include Accounting::Usage::Result

    getter id : String?
    getter model : String?

    def initialize(*, @id : String?, @model : String?)
    end
  end

  # TODO(2.0 port): needs Image (image.rb). Protocol assigns `config`.
  class Image
    include Accounting::Usage::Result

    getter url : String?
    getter model : String?
    property config : Configuration?

    def initialize(*, @url : String? = nil, @model : String? = nil)
    end
  end

  # TODO(2.0 port): needs Video (video.rb). Protocol reads `url` and
  # `to_blob` to extend a video.
  class Video
    getter url : String?
    getter model : String?

    def initialize(*, @url : String? = nil, @data : String? = nil, @model : String? = nil)
    end

    # The video's bytes, as a String.
    def to_blob : String
      @data || ""
    end
  end

  # TODO(2.0 port): needs VideoJob (video_job.rb). Protocol builds one with
  # `id:`, `protocol:`, and `model:`, and calls `refresh`, which asks the
  # protocol for the job's state with `Protocol#refresh_video_job`.
  class VideoJob
    getter id : String
    getter protocol : Protocol
    getter model : String?
    property status : String
    getter duration : Int64 | Float64 | Nil
    getter resolution : String?

    def initialize(*, @id : String, @protocol : Protocol, @model : String? = nil, status : String | Symbol = "pending",
                   @duration : Int64 | Float64 | Nil = nil, @resolution : String? = nil)
      @status = status.to_s
    end

    def refresh : VideoJob
      @protocol.refresh_video_job(self)
    end
  end

  # TODO(2.0 port): needs Speech (speech.rb). Protocol reads `format` and
  # `mime_type`.
  class Speech
    include Accounting::Usage::Result

    getter data : Bytes
    getter model : String?
    getter voice : String?
    getter format : String
    getter mime_type : String?

    def initialize(*, @data : Bytes, @model : String?, @voice : String? = nil, @format : String = "mp3",
                   @mime_type : String? = nil)
    end
  end

  # TODO(2.0 port): needs SpeechChunk (speech_chunk.rb).
  class SpeechChunk
    getter data : Bytes
    getter format : String
    getter mime_type : String?

    def initialize(*, @data : Bytes, @format : String, @mime_type : String? = nil)
    end
  end

  # TODO(2.0 port): needs Transcription (transcription.rb).
  class Transcription
    include Accounting::Usage::Result

    getter text : String
    getter model : String?

    def initialize(*, @text : String, @model : String?)
    end
  end

  # TODO(2.0 port): needs TranscriptionChunk (transcription_chunk.rb).
  class TranscriptionChunk
    getter type : String
    getter delta : String?
    getter text : String?

    def initialize(*, type : String | Symbol, @delta : String? = nil, @text : String? = nil)
      @type = type.to_s
    end
  end

  # TODO(2.0 port): needs OCR (ocr.rb).
  class OCR
    include Accounting::Usage::Result

    getter model : String?

    def initialize(*, @model : String?)
    end
  end

  # TODO(2.0 port): needs Rerank (rerank.rb).
  class Rerank
    include Accounting::Usage::Result

    getter model : String?

    def initialize(*, @model : String?)
    end
  end

  # TODO(2.0 port): needs Judgment (judgment.rb).
  class Judgment
    include Accounting::Usage::Result

    getter model : String?

    def initialize(*, @model : String?)
    end
  end

  # TODO(2.0 port): needs Tokenization (tokenization.rb).
  class Tokenization
    getter ids : Array(Int64)
    getter model : String?

    def initialize(*, @ids : Array(Int64), @model : String?)
    end
  end

  # TODO(2.0 port): needs CachedContent (cached_content.rb).
  class CachedContent
    getter name : String

    def initialize(*, @name : String)
    end
  end

  # TODO(2.0 port): needs ResearchJob (research_job.rb).
  class ResearchJob
    getter id : String

    def initialize(*, @id : String)
    end
  end

  # TODO(2.0 port): needs Batch (batch.rb). A batch protocol returns one
  # `Batch::Result` per answered request: ruby_llm's
  # `[index, result, failure_status, billed]` Array, where `result` is the
  # Message or Embedding (nil when the request failed), `failure_status` is
  # "failed" or "cancelled", and `billed` is the usage a failed request was
  # still charged (`{tokens:, model:}`).
  class Batch
    record Billed, tokens : Tokens, model : String?
    record Result, index : Int32, result : Message | Embedding | Nil = nil, failure_status : String? = nil,
      billed : Billed? = nil
  end
end
