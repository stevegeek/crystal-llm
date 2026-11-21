# ported from lib/ruby_llm/protocol/unsupported_operations.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Protocol
    # Turns the NotImplementedError of a missing seam into an Error naming the
    # provider and the operation. It wraps only Protocol's own methods, so a
    # subclass that replaces an operation answers for its own errors.
    #
    # ruby_llm prepends a module that wraps each operation. Crystal has no
    # `prepend`, so each of Protocol's own operations runs its body inside
    # `unsupported_operation`:
    #
    #     def embed(...)
    #       unsupported_operation("embed") { ... }
    #     end
    #
    # A subclass that overrides an operation and calls `super` still gets the
    # translation for the part `super` runs, as in ruby_llm.
    #
    # :nodoc:
    module UnsupportedOperations
      OPERATIONS = {
        "tool_approval_response" => "remote tool approvals",
        "render"                 => "chat",
        "count_tokens"           => "token counting",
        "tokenize"               => "text tokenization",
        "compact"                => "manual compaction",
        "list_models"            => "model listing",
        "embed"                  => "embeddings",
        "moderate"               => "moderation",
        "paint"                  => "image generation",
        "animate_later"          => "video generation",
        "find_video_job"         => "video generation",
        "refresh_video_job"      => "video generation",
        "speak"                  => "speech generation",
        "transcribe"             => "transcription",
        "ocr"                    => "OCR",
        "rerank"                 => "reranking",
        "judge"                  => "judgments",
        "cache_content"          => "explicit content caching",
        "find_cache"             => "explicit content caching",
        "delete_cache"           => "explicit content caching",
        "extend_cache"           => "explicit content caching",
      }

      # Runs the block, turning a NotImplementedError raised by a seam the
      # protocol does not define into "<Provider> doesn't support <label>".
      private def unsupported_operation(operation : String, &)
        yield
      rescue NotImplementedError
        raise Error.new("#{@provider.name} doesn't support #{OPERATIONS[operation]}")
      end
    end
  end
end
