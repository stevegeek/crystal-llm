# ported from lib/ruby_llm/protocols/gemini/long_decode.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Gemini can pause a long response with a continuation token. Each
      # hop resends the same request with the newest token, and the hops
      # join into one assistant message.
      #
      # :nodoc:
      module LongDecode
        @unfinished : Message? = nil

        def complete(messages : Array(Message), **options) : Message
          @unfinished = messages.last?.try { |message| message if message.continuation }
          super(messages, **options)
        end

        def complete_request(payload : Payload, headers : Headers, *, usage_recorder : UsageRecorder? = nil,
                             progress_recorder : ProgressRecorder? = nil, on_chunk : ChunkHandler? = nil) : Message
          segments = [@unfinished].compact
          parts = @unfinished.try(&.raw_content).try { |raw| raw.as_a?.try(&.dup) || [raw] } || [] of JSON::Any

          loop do
            hop = super(payload, headers, usage_recorder: usage_recorder, on_chunk: on_chunk)
            segments << hop
            parts.concat(hop_parts(hop))
            continuation = hop.continuation
            return segments.size == 1 ? hop : join_hops(segments, parts) unless continuation

            if segments[...-1].any? { |segment| segment.continuation == continuation }
              raw = hop.raw
              raise Error.new("Gemini repeated a continuation token",
                response: raw.is_a?(Transport::Response) ? raw : nil)
            end

            progress_recorder.try(&.call(join_hops(segments, parts, continuation: continuation)))
            payload = payload.merge({"continuationToken" => continuation})
          end
        end

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          @stream_parts = nil
          @stream_metadata_calls = nil
          @stream_citation_parts = nil
          super(payload, additional_headers) { |chunk| block.call(chunk) }
        end

        private def hop_parts(hop : Message) : Array(JSON::Any)
          if raw_content = hop.raw_content
            return raw_content.as_a? || [raw_content]
          end
          if stream_parts = @stream_parts
            return stream_parts
          end

          raw = hop.raw
          body = raw.is_a?(Transport::Response) ? raw.body : raw
          json_list(dig(body, "candidates", 0, "content", "parts"))
        end

        private def join_hops(segments : Array(Message), parts : Array(JSON::Any),
                              continuation : JSON::Any? = nil) : Message
          final = segments.last
          Message.new(
            role: "assistant",
            content: join_text(segments.map(&.content)),
            thinking: join_thinking(segments),
            attachments: segments.flat_map(&.attachments),
            citations: join_citations(segments),
            tool_calls: join_tool_calls(segments),
            server_tool_calls: segments.flat_map(&.server_tool_calls),
            raw_content: join_raw_content(parts, continuation),
            continuation: continuation,
            tokens: Tokens.aggregate(segments.map(&.tokens)),
            usage_entries: segments.flat_map(&.crystal_llm_usage_entries),
            finish_reason: final.finish_reason,
            model: final.model,
            raw: final.raw
          )
        end

        private def join_text(values : Array(String?)) : String?
          text = values.compact.join
          text unless text.empty?
        end

        private def join_thinking(segments : Array(Message)) : Thinking?
          thoughts = segments.compact_map(&.thinking)
          Thinking.build(text: join_text(thoughts.map(&.text)), signature: thoughts.compact_map(&.signature).last?)
        end

        private def join_tool_calls(segments : Array(Message)) : ToolCall::Collection?
          calls = ToolCall::Collection.new
          segments.each do |segment|
            segment.tool_calls.to_h.each { |key, call| calls[key] = call }
          end
          calls unless calls.empty?
        end

        private def join_raw_content(parts : Array(JSON::Any), continuation : JSON::Any?) : JSON::Any?
          return JSON::Any.new(without_search_suggestions(parts)) if continuation
          return unless parts.any? { |part| server_tool_part?(part) } ||
                        parts.count { |part| truthy_value(dig(part, "thoughtSignature")) } > 1

          JSON::Any.new(without_search_suggestions(parts))
        end

        private def join_citations(segments : Array(Message)) : Array(Citation)
          offset = 0_i64
          segments.flat_map do |segment|
            citations = segment.citations.map do |citation|
              start_index = citation.start_index
              next citation unless start_index

              fields = citation.to_h
              fields["start_index"] = JSON::Any.new(start_index + offset)
              citation.end_index.try { |end_index| fields["end_index"] = JSON::Any.new(end_index + offset) }
              Citation.from_h(fields)
            end
            offset += segment.content.to_s.size
            citations
          end
        end
      end
    end
  end
end
