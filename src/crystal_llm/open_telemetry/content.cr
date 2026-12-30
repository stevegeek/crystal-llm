# ported from lib/ruby_llm/open_telemetry/content.rb @ ruby_llm 2.3.0
require "json"
require "uri"

module CrystalLLM
  class OpenTelemetry < Instrumenter
    # The opt-in content attributes, in the GenAI semantic conventions'
    # message format. Attachments are described, never sent as bytes.
    #
    # Parts are built as `JSON::Any` objects whose keys keep ruby_llm's
    # order, and recorded as JSON text.
    #
    # :nodoc:
    module Content
      alias Payload = Support::Instrumentation::Payload
      alias Part = Hash(String, JSON::Any)

      def self.request(operation : String, payload : Payload) : AttributeMap
        attributes = case operation
                     when "chat"
                       messages = payload["input_messages"]?.as?(Array(Message)) || [] of Message
                       chat_request(messages)
                     when "execute_tool"
                       arguments = payload["tool_arguments"]?.as?(Hash(String, JSON::Any))
                       {"gen_ai.tool.call.arguments" => arguments.try(&.to_json).as(String?)}
                     else
                       {} of String => String?
                     end
        compact(attributes)
      end

      def self.response(operation : String, payload : Payload) : AttributeMap
        attributes = case operation
                     when "chat"         then chat_response(payload["response"]?)
                     when "execute_tool" then {"gen_ai.tool.call.result" => tool_result(payload["result"]?).as(String?)}
                     else                     {} of String => String?
                     end
        compact(attributes)
      end

      def self.chat_request(messages : Array(Message)) : Hash(String, String?)
        system, conversation = messages.partition { |message| message.role == "system" }
        {
          "gen_ai.system_instructions" => (json(system.flat_map { |message| parts(message) }) if system.any?),
          "gen_ai.input.messages"      => (json(conversation.map { |message| message(message) }) if conversation.any?),
        }
      end

      def self.chat_response(response : Support::Instrumentation::Value) : Hash(String, String?)
        return {} of String => String? unless response.is_a?(Message)

        output = message(response)
        response.finish_reason.try { |reason| output["finish_reason"] = JSON::Any.new(reason) }
        {"gen_ai.output.messages" => json([output]).as(String?)}
      end

      def self.message(message : Message) : Part
        {"role" => JSON::Any.new(message.role), "parts" => JSON::Any.new(parts(message).map { |part| JSON::Any.new(part) })}
      end

      def self.parts(message : Message) : Array(Part)
        return tool_parts(message) if message.role == "tool"

        thinking = message.thinking.try(&.text)
        parts = [] of Part
        parts << part({"type" => "reasoning", "content" => thinking}) if present?(thinking)
        parts << part({"type" => "text", "content" => message.content}) if present?(message.content)
        message.attachments.each { |attachment| parts << attachment(attachment) }
        message.tool_calls.each { |call| parts << tool_call(call) }
        parts
      end

      def self.tool_parts(message : Message) : Array(Part)
        [part({"type" => "tool_call_response", "id" => message.tool_call_id, "response" => message.content})] +
          message.attachments.map { |attachment| attachment(attachment) }
      end

      def self.tool_call(call : ToolCall) : Part
        {"type" => JSON::Any.new("tool_call"), "id" => JSON::Any.new(call.id), "name" => JSON::Any.new(call.name),
         "arguments" => JSON::Any.new(call.arguments)}
      end

      def self.attachment(attachment : Attachment) : Part
        described = part({"modality" => attachment.type, "mime_type" => attachment.mime_type})
        if attachment.provider_file?
          part({"type" => "file"}).merge(described).merge(part({"file_id" => attachment.provider_file_id}))
        elsif attachment.url?
          part({"type" => "uri"}).merge(described).merge(part({"uri" => uri_without_credentials(attachment.source)}))
        else
          part({"type" => "attachment"}).merge(described).merge(part({"filename" => attachment.filename}))
        end
      end

      # What the model receives from the tool, with attachments described.
      def self.tool_result(result : Support::Instrumentation::Value) : String?
        return if result.nil?
        return unless result.is_a?(ToolResult)

        content, attachments = Tool.split_result(result)
        return content if attachments.empty?

        parts = [] of Part
        parts << part({"type" => "text", "content" => content}) if present?(content)
        attachments.each { |item| parts << attachment(item) }
        json(parts)
      end

      # Signed URLs carry access credentials in their query string.
      def self.uri_without_credentials(source : URI | Path | IO | UploadedFile) : String
        uri = source.is_a?(URI) ? source : URI.parse(source.to_s)
        URI.new(scheme: uri.scheme, host: uri.host, port: uri.port, path: uri.path).to_s
      end

      def self.present?(text : String?) : Bool
        !text.nil? && !text.empty?
      end

      private def self.json(value : Array(Part)) : String
        value.to_json
      end

      private def self.part(fields : Hash(String, _)) : Part
        fields.transform_values { |value| JSON::Any.new(value) }
      end

      private def self.compact(attributes : Hash(String, String?)) : AttributeMap
        compacted = AttributeMap.new
        attributes.each { |key, value| compacted[key] = value unless value.nil? }
        compacted
      end
    end
  end
end
