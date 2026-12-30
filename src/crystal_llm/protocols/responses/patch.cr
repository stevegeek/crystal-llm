# ported from lib/ruby_llm/protocols/responses/patch.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # The apply_patch tool. Each apply_patch_call becomes a call of the
      # chat's file tool that makes the same change: write_file for a new
      # file, edit_file for the hunks of an update, and delete_file. Its
      # result answers the call as apply_patch_call_output.
      module Patch
        END_OF_FILE = "*** End of File"

        def parse_patch_calls(output : Array(JSON::Any)) : Array(ToolCall)
          output.select { |item| Chat.item_type(item) == "apply_patch_call" }.map do |item|
            name, arguments = patch_change(item["operation"]?.try(&.as_h?) || Payload.new)
            ToolCall.new(provider_call_id: Support::JSONValue.string?(item["call_id"]?), name: name,
              arguments: arguments)
          end
        end

        def patch_change(operation : Payload) : {String, Payload}
          path = operation["path"]?
          diff = Support::JSONValue.string?(operation["diff"]?)
          case operation["type"]?.try(&.as_s?)
          when "create_file" then {"write_file", json(path: path, content: created_content(diff))}
          when "delete_file" then {"delete_file", json(path: path)}
          else                    {"edit_file", json(path: path, edits: patch_edits(diff))}
          end
        end

        def created_content(diff : String?) : String
          diff_lines(diff).join { |line| "#{line.lchop('+')}\n" }
        end

        # Each hunk replaces its context and removed lines with its context
        # and added lines. The edit tool finds those lines in the file, whole,
        # and at its end for a hunk that says so.
        def patch_edits(diff : String?) : Array(Payload)
          hunks = diff_lines(diff).slice_before(&.starts_with?("@@")).to_a
          hunks.compact_map do |hunk|
            lines = hunk.reject { |line| line.starts_with?("@@") || line == END_OF_FILE }
            next if lines.empty?

            json(old_text: hunk_text(lines, '+'), new_text: hunk_text(lines, '-'),
              whole_lines: true, end_of_file: hunk.includes?(END_OF_FILE))
          end
        end

        def hunk_text(lines : Array(String), other_side : Char) : String
          lines.reject(&.starts_with?(other_side)).join { |line| "#{line[1..]?}\n" }
        end

        # Ruby's `split` leaves out the empty lines at the end.
        def diff_lines(diff : String?) : Array(String)
          lines = diff.to_s.split(/\r?\n/)
          while lines.last?.try(&.empty?)
            lines.pop
          end
          lines
        end

        def patch_calls(messages : Array(Message)) : Hash(String, JSON::Any)
          replayed_calls(messages, "apply_patch_call")
        end

        def render_patch_result(message : Message) : JSON::Any
          error = message.tool_error_message
          json_value({type: "apply_patch_call_output", call_id: message.provider_call_id,
                      status: error ? "failed" : "completed", output: error || message.content.to_s})
        end
      end
    end
  end
end
