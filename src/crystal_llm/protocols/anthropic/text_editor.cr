# ported from lib/ruby_llm/protocols/anthropic/text_editor.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # The text editor tool. When the chat has files and no tool of its own
      # by the editor's name, each command becomes a call of the file tool
      # that does the same: view reads a file or lists a folder, create
      # writes a file, and str_replace and insert edit one.
      module TextEditor
        EDITOR  = "str_replace_based_edit_tool"
        FOLDERS = ["", ".", "/"]

        # The name and the arguments of a call of a file tool.
        alias FileCall = {String, Hash(String, JSON::Any)}

        def editor_tool_call(call : ToolCall, tools : Hash(String, Tool)) : ToolCall?
          return unless call.name == EDITOR && call.namespace.nil?

          reader = tools["read_file"]?
          return if tools.has_key?(EDITOR) || reader.nil?

          name, arguments = editor_change(call.arguments, reader)
          ToolCall.new(id: call.id, provider_call_id: call.provider_call_id, name: name, arguments: arguments)
        end

        def editor_change(input : Hash(String, JSON::Any), reader : Tool) : FileCall
          path = input["path"]?
          case input["command"]?.try(&.as_s?)
          when "create" then {"write_file", json(path: path, content: input["file_text"]?)}
          when "str_replace"
            {"edit_file", json(path: path, old_text: input["old_str"]?,
              new_text: Support::JSONValue.string?(input["new_str"]?).to_s)}
          when "insert"
            {"edit_file", json(path: path, insert_line: input["insert_line"]?, new_text: input["insert_text"]?)}
          else editor_view(path, input["view_range"]?.try(&.as_a?), reader)
          end
        end

        def editor_view(path : JSON::Any?, range : Array(JSON::Any)?, reader : Tool) : FileCall
          return {"list_files", json(path: path)} if range.nil? && folder?(path, reader)

          first = Support::JSONValue.integer?(range.try(&.[0]?))
          last = Support::JSONValue.integer?(range.try(&.[1]?))
          limit = last - first + 1 if first && last && last.positive?
          {"read_file", compact(json(path: path, offset: first, limit: limit))}
        end

        def folder?(path : JSON::Any?, reader : Tool) : Bool
          name = Support::JSONValue.string?(path)
          return true if FOLDERS.includes?(name.to_s) || name.to_s.ends_with?('/')

          reader.responds_to?(:folder?) ? reader.folder?(name.to_s) : false
        end
      end
    end
  end
end
