# ported from lib/ruby_llm/protocols/responses/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Streaming methods of the OpenAI Responses API. Events are semantic:
      # each SSE data frame carries a `type` describing what changed.
      module Streaming
        ERROR_STATUSES = ChatCompletions::Streaming::ERROR_STATUSES.merge({"too_many_requests" => 429})

        # Where a piece of streamed text sits: its output item and its
        # content part.
        alias ContentPosition = {Int64, Int64}

        @citation_content_lengths : Hash(ContentPosition, Int64)? = nil
        @citation_markers : Hash(ContentPosition, CitationMarkers)? = nil
        @reasoning_output_index : Int64? = nil
        @text_output_index : Int64? = nil

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          @citation_content_lengths = Hash(ContentPosition, Int64).new(0_i64)
          @citation_markers = {} of ContentPosition => CitationMarkers
          @reasoning_output_index = nil
          @text_output_index = nil
          super(payload, additional_headers) { |chunk| block.call(chunk) }
        end

        def stream_finished?(data : Hash(String, JSON::Any), chunk : Chunk) : Bool
          {"response.completed", "response.incomplete"}.includes?(data["type"]?.try(&.as_s?))
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          case data["type"]?.try(&.as_s?)
          when "response.output_text.delta", "response.refusal.delta"
            build_text_chunk(data)
          when "response.reasoning_summary_text.delta"
            chunk thinking: Thinking.build(text: Support::JSONValue.string?(data["delta"]?))
          when "response.reasoning_summary_part.added"
            build_reasoning_summary_part_chunk(data)
          when "response.output_text.done", "response.refusal.done"
            build_text_done_chunk(data)
          when "response.output_text.annotation.added"
            build_annotation_chunk(data)
          when "response.content_part.added"
            build_content_part_added_chunk(data)
          when "response.output_item.added"
            build_item_added_chunk(data)
          when "response.function_call_arguments.delta"
            chunk tool_calls: {
              output_index(data) => ToolCall.new(name: nil, arguments: Support::JSONValue.string?(data["delta"]?)),
            }
          when "response.output_item.done"
            build_item_done_chunk(data)
          when "response.completed", "response.incomplete"
            build_final_chunk(data)
          when "response.failed"
            raise_failed_response(data["response"]? || JSON::Any.new({} of String => JSON::Any))
            chunk
          else
            chunk
          end
        end

        def build_text_chunk(data : Hash(String, JSON::Any)) : Chunk
          text_content_chunk(data, citation_markers(data).feed(Support::JSONValue.string?(data["delta"]?)))
        end

        def build_text_done_chunk(data : Hash(String, JSON::Any)) : Chunk
          text_content_chunk(data, citation_markers(data).finish)
        end

        def text_content_chunk(data : Hash(String, JSON::Any), content : String?) : Chunk
          citation_content_lengths[citation_content_position(data)] += content.to_s.size
          chunk content: content
        end

        def build_annotation_chunk(data : Hash(String, JSON::Any)) : Chunk
          position = citation_content_position(data)
          offset = citation_content_lengths.sum { |key, length| key < position ? length : 0_i64 }

          annotations = JSON::Any.new([data["annotation"]? || JSON::Any.new(nil)])
          chunk citations: offset_citations(parse_annotations(annotations, nil), offset, nil, citation_markers(data))
        end

        def citation_markers(data : Hash(String, JSON::Any)) : CitationMarkers
          markers = (@citation_markers ||= {} of ContentPosition => CitationMarkers)
          markers[citation_content_position(data)] ||= CitationMarkers.new
        end

        def stream_remainder : Chunk?
          content = (@citation_markers.try(&.values) || [] of CitationMarkers).compact_map(&.finish).join
          chunk content: content unless content.empty?
        end

        def citation_content_position(data : Hash(String, JSON::Any)) : ContentPosition
          {Support::JSONValue.integer?(data["output_index"]?) || 0_i64,
           Support::JSONValue.integer?(data["content_index"]?) || 0_i64}
        end

        def build_reasoning_summary_part_chunk(data : Hash(String, JSON::Any)) : Chunk
          index = Support::JSONValue.integer?(data["output_index"]?)
          earlier_item = !@reasoning_output_index.nil? && @reasoning_output_index != index
          @reasoning_output_index = index
          return chunk unless earlier_item || (Support::JSONValue.integer?(data["summary_index"]?) || 0_i64).positive?

          chunk thinking: Thinking.build(text: "\n\n")
        end

        def build_item_added_chunk(data : Hash(String, JSON::Any)) : Chunk
          item = data["item"]?
          return chunk unless item && Chat.item_type(item) == "function_call"

          chunk tool_calls: {
            output_index(data) => ToolCall.new(provider_call_id: Support::JSONValue.string?(item["call_id"]?),
              name: Support::JSONValue.string?(item["name"]?),
              namespace: Support::JSONValue.string?(item["namespace"]?), arguments: ""),
          }
        end

        def build_content_part_added_chunk(data : Hash(String, JSON::Any)) : Chunk
          part = data["part"]?
          return chunk unless part && Chat::MESSAGE_TEXT_KEYS.has_key?(Chat.item_type(part))

          index = Support::JSONValue.integer?(data["output_index"]?)
          earlier_item = !@text_output_index.nil? && @text_output_index != index
          @text_output_index = index
          return chunk unless earlier_item

          citation_content_lengths[{index || 0_i64, -1_i64}] += Chat::MESSAGE_SEPARATOR.size
          chunk content: Chat::MESSAGE_SEPARATOR
        end

        def build_item_done_chunk(data : Hash(String, JSON::Any)) : Chunk
          item = data["item"]?
          return chunk unless item
          return build_function_call_done_chunk(data) if Chat.item_type(item) == "function_call"

          signature = Support::JSONValue.string?(item.as_h?.try(&.["encrypted_content"]?))
          return chunk unless Chat.item_type(item) == "reasoning" && signature

          chunk thinking: Thinking.build(text: nil, signature: signature)
        end

        def build_function_call_done_chunk(data : Hash(String, JSON::Any)) : Chunk
          item = data["item"]
          arguments = completed_function_call_arguments(item["arguments"]?)
          return chunk unless arguments

          chunk tool_calls: {
            output_index(data) => ToolCall.new(provider_call_id: Support::JSONValue.string?(item["call_id"]?),
              name: Support::JSONValue.string?(item["name"]?),
              namespace: Support::JSONValue.string?(item["namespace"]?), arguments: arguments),
          }
        end

        def completed_function_call_arguments(arguments : JSON::Any?) : Hash(String, JSON::Any)?
          text = arguments.try(&.as_s?)
          return unless text

          JSON.parse(text).as_h?
        rescue JSON::ParseException
          nil
        end

        def build_final_chunk(data : Hash(String, JSON::Any)) : Chunk
          response = data["response"]? || JSON::Any.new({} of String => JSON::Any)
          output = response.as_h?.try(&.["output"]?).try(&.as_a?) || [] of JSON::Any
          server_tool_calls = parse_server_tool_items(output)
          finish_reason = parse_finish_reason(response)

          chunk(
            **parse_usage(response.as_h?.try(&.["usage"]?)),
            reported_cost: usage_reported_cost(response.as_h?.try(&.["usage"]?)),
            model: Support::JSONValue.string?(response.as_h?.try(&.["model"]?)),
            tool_calls: parse_final_tool_calls(output, finish_reason: finish_reason),
            finish_reason: finish_reason,
            content_filters: ChatCompletions::ContentFilters.parse_content_filters(response),
            citations: parse_citations(response, output, streamed_parts: streamed_citation_parts),
            server_tool_calls: server_tool_calls,
            raw_content: keep_raw_output?(output, server_tool_calls) ? JSON::Any.new(output) : nil,
            phase: parse_phase(output),
            server_tool_use: parse_server_tool_use(response)
          )
        end

        def parse_final_tool_calls(output : Array(JSON::Any), *,
                                   finish_reason : String?) : Hash(ToolCall::Collection::Key, ToolCall)
          calls = parse_tool_approvals(output, finish_reason: finish_reason).values + parse_computer_calls(output) +
                  parse_shell_calls(output) + parse_patch_calls(output)
          ToolCall.index(calls, by: "provider_call_id")
        end

        def streamed_citation_parts : Chat::StreamedParts
          offset = 0_i64
          parts = Chat::StreamedParts.new
          citation_content_lengths.to_a.sort_by!(&.[0]).each do |(position, length)|
            markers = @citation_markers.try(&.[position]?) || CitationMarkers.new
            parts[position] = {offset, length, markers}
            offset += length
          end
          parts
        end

        # Raises the error a failed response reports.
        def raise_failed_response(response : JSON::Any) : Nil
          body = JSON::Any.new({"error" => response.as_h?.try(&.["error"]?) || JSON::Any.new(nil)})
          raise_stream_error(body.to_json, body, nil)
        end

        # OpenAI reports a stream error as a flat event carrying a code. Azure
        # nests the code and type under an error object, as a failed response
        # and Chat Completions do.
        private def parse_streaming_error(data : String) : {Int32?, String?}?
          event = JSON.parse(data)
          error = stream_error(event)
          return super unless error

          status = ERROR_STATUSES[Support::JSONValue.string?(error["code"]?) || ""]? ||
                   ERROR_STATUSES.fetch(Support::JSONValue.string?(error["type"]?) || "", 400)
          {status, Support::JSONValue.string?(error["message"]?)}
        end

        def stream_error(event : JSON::Any) : Hash(String, JSON::Any)?
          fields = event.as_h?
          return unless fields

          if nested = fields["error"]?.try(&.as_h?)
            return nested
          end

          fields if fields["type"]?.try(&.as_s?) == "error"
        end

        def chunk(*, content : String? = nil, **attributes) : Chunk
          Chunk.new(**attributes, role: "assistant", content: content)
        end

        private def citation_content_lengths : Hash(ContentPosition, Int64)
          @citation_content_lengths ||= Hash(ContentPosition, Int64).new(0_i64)
        end

        # The key of a streamed tool call: the index of its output item.
        private def output_index(data : Hash(String, JSON::Any)) : ToolCall::Collection::Key
          Support::JSONValue.integer?(data["output_index"]?)
        end
      end
    end
  end
end
