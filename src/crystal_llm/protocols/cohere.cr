# ported from lib/ruby_llm/protocols/cohere.rb @ ruby_llm 2.3.0
require "json"
require "./chat_completions"
require "./files"

module CrystalLLM
  module Protocols
    # The Cohere v2 API, a native wire format shared by Cohere's own host and
    # the platforms that serve Command, Embed, Rerank, and Transcribe models.
    #
    # Divergences from ruby_llm:
    # - The mixin modules keep ruby_llm's names, so inside this class and its
    #   subclasses `Chat`, `Models`, `OCR`, `Rerank`, `Tokenization`, `Tools`,
    #   and `Transcription` name those modules: the top-level types are
    #   written `CrystalLLM::OCR`, `CrystalLLM::Rerank`, and so on.
    # - ruby_llm's `module_function` helpers are methods of the protocol.
    #   `Media` and `Tools` can also be called on the module, as ruby_llm
    #   calls them (`Media.render_content(text, attachments)`).
    # - Finish reasons and tool choices are Strings; rendered messages,
    #   content blocks, and tools are `Hash(String, JSON::Any)`.
    class Cohere < Protocol
    end
  end
end

require "./cohere/avro"
require "./cohere/datasets"
require "./cohere/batch_requests"
require "./cohere/batches"
require "./cohere/chat"
require "./cohere/embeddings"
require "./cohere/media"
require "./cohere/models"
require "./cohere/ocr"
require "./cohere/tokenization"
require "./cohere/rerank"
require "./cohere/streaming"
require "./cohere/tools"
require "./cohere/transcription"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      include Cohere::Batches
      include Cohere::Chat
      include Cohere::Embeddings
      include Cohere::Media
      include Cohere::Models
      include Cohere::OCR
      include Cohere::Tokenization
      include Cohere::Rerank
      include Cohere::Streaming
      include Cohere::Tools
      include Cohere::Transcription
      include ChatCompletions::RequestShapes

      # Ruby's `Array(value)` over wire data.
      private def json_list(value : JSON::Any?) : Array(JSON::Any)
        return [] of JSON::Any if value.nil? || value.raw.nil?

        value.as_a? || [value]
      end

      # Ruby's `value || other` over wire data: *value* unless it is
      # missing, JSON null, or false.
      private def truthy_value(value : JSON::Any?) : JSON::Any?
        value if Support::JSONValue.truthy?(value)
      end
    end
  end
end
