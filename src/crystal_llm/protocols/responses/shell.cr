# ported from lib/ruby_llm/protocols/responses/shell.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # The shell tool in local mode. A shell_call the response does not
      # answer itself asks the application to run its commands, so each
      # command becomes a shell run of the chat's code execution tool, and
      # their results answer the call as one shell_call_output. Each run
      # carries the shell_call's call_id with its position.
      module Shell
        SEPARATOR           = "/"
        SHELL_OUTPUT_FIELDS = %w[exit_code stdout stderr error]
        CUT_EXIT_CODE       = /\A\{\s*"exit_code":\s*(-?\d+)/

        def parse_shell_calls(output : Array(JSON::Any)) : Array(ToolCall)
          answered = answered_shell_calls(output)
          output.select { |item| local_shell_call?(item, answered) }.flat_map do |item|
            shell_commands(item).map_with_index do |command, index|
              ToolCall.new(provider_call_id: "#{Support::JSONValue.string?(item["call_id"]?)}#{SEPARATOR}#{index}",
                name: CrystalLLM::CodeExecution.tool_name,
                arguments: json(language: "shell", code: command))
            end
          end
        end

        def local_shell_call?(item : JSON::Any, answered : Array(String)) : Bool
          Chat.item_type(item) == "shell_call" && !answered.includes?(item["call_id"]?.try(&.as_s?))
        end

        def answered_shell_calls(output : Array(JSON::Any)) : Array(String)
          output.compact_map do |item|
            Support::JSONValue.string?(item["call_id"]?) if Chat.item_type(item) == "shell_call_output"
          end
        end

        def local_shell_output?(output : Array(JSON::Any)) : Bool
          answered = answered_shell_calls(output)
          output.any? { |item| local_shell_call?(item, answered) }
        end

        def shell_calls(messages : Array(Message)) : Hash(String, JSON::Any)
          replayed_calls(messages, "shell_call")
        end

        def shell_call_id(message : Message, calls : Hash(String, JSON::Any)) : String?
          call_id = message.provider_call_id.to_s.rpartition(SEPARATOR).first
          call_id if calls.has_key?(call_id)
        end

        # A shell_call is answered once every one of its commands has a
        # result, at the position of the last of them.
        def render_shell_result(message : Message, messages : Array(Message), call : JSON::Any) : Array(JSON::Any)
          call_id = call["call_id"].as_s
          prefix = "#{call_id}#{SEPARATOR}"
          results = messages.select(&.provider_call_id.to_s.starts_with?(prefix))
          unless results.last?.try(&.same?(message)) && results.size == shell_commands(call).size
            return [] of JSON::Any
          end

          limit = Support::JSONValue.integer?(Support::JSONValue.dig?(call, "action", "max_output_length"))
          results = results.sort_by { |result| result.provider_call_id.to_s.lchop(prefix).to_i? || 0 }
          answer = compact(json(type: "shell_call_output", call_id: call_id, max_output_length: limit,
            output: results.map { |result| render_shell_run(result, limit) }))
          [JSON::Any.new(answer)] + render_shell_files(call_id, results)
        end

        # shell_call_output carries only text, so the files the commands
        # left, and the report's notes about them, follow it.
        def render_shell_files(call_id : String, results : Array(Message)) : Array(JSON::Any)
          notes = results.flat_map { |result| shell_notes(shell_report(result)) }
          attachments = results.flat_map(&.attachments)
          return [] of JSON::Any if notes.empty? && attachments.empty?

          parts = [json_value({type: "input_text", text: ["Files from shell call #{call_id}:"].concat(notes).join("\n")})]
          rendered = attachments.empty? ? nil : render_content(nil, attachments)
          parts.concat(rendered) if rendered.is_a?(Array)
          [json_value({role: "user", content: parts})]
        end

        def shell_notes(report : Payload) : Array(String)
          report.reject(SHELL_OUTPUT_FIELDS).map do |key, value|
            values = value.as_a? || [Support::JSONValue.presence(value)].compact
            "#{key}: #{values.join(", ") { |entry| Support::JSONValue.string?(entry) || entry.to_json }}"
          end
        end

        def render_shell_run(result : Message, limit : Int64?) : Payload
          report = shell_report(result)
          stderr = [report["stderr"]?, report["error"]?].compact_map { |text| Support::JSONValue.string?(text) }
            .reject(&.empty?).join("\n")
          json(stdout: limited(Support::JSONValue.string?(report["stdout"]?), limit), stderr: limited(stderr, limit),
            outcome: shell_outcome(report))
        end

        # A cut report keeps its error with a note after it.
        def shell_outcome(report : Payload) : Payload
          error = Support::JSONValue.string?(report["error"]?).to_s
          return json(type: "timeout") if error.starts_with?(CrystalLLM::CodeExecution::TIMEOUT_ERROR)

          json(type: "exit", exit_code: report["exit_code"]?.try(&.as_i64?) || 1)
        end

        def shell_report(result : Message) : Payload
          text = result.content.to_s
          JSON.parse(text).as_h? || json(stdout: text)
        rescue JSON::ParseException
          cut_shell_report(result.content.to_s)
        end

        # A report too long to keep whole is stored as its start, which is no
        # longer JSON but still opens with the exit code.
        def cut_shell_report(text : String) : Payload
          compact(json(exit_code: text[CUT_EXIT_CODE, 1]?.try(&.to_i64), stdout: text))
        end

        def limited(text : String?, limit : Int64?) : String
          limit ? text.to_s[0, limit] : text.to_s
        end

        private def shell_commands(call : JSON::Any) : Array(JSON::Any)
          Support::JSONValue.dig?(call, "action", "commands").try(&.as_a?) || [] of JSON::Any
        end
      end
    end
  end
end
