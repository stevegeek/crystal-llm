# ported from lib/ruby_llm/protocols/responses/computer.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # The computer tool. A computer_call carries an ordered batch of actions
      # and takes one screenshot back, so each action becomes a call to the
      # application's tool of that name in the computer namespace, and a
      # screenshot call closes the batch. The closing call answers with the
      # computer_call's own call_id; the actions before it carry that id with
      # their position.
      module Computer
        NAMESPACE        = "computer"
        ACTION_SEPARATOR = "/"
        SCREENSHOT       = "screenshot"
        SKIPPED_ACTION   = "Not executed: an earlier computer action in this turn failed."

        # A computer_call_output must carry an image, so a screenshot result
        # without one answers with a blank pixel and the reason.
        BLANK_SCREENSHOT = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk" \
                           "YAAAAAYAAjCB0C8AAAAASUVORK5CYII="

        def parse_computer_calls(output : Array(JSON::Any)) : Array(ToolCall)
          output.select { |item| computer_call?(item) }.flat_map { |item| computer_tool_calls(item) }
        end

        def computer_tool_calls(item : JSON::Any) : Array(ToolCall)
          call_id = Support::JSONValue.string?(item["call_id"]?)
          actions = item["actions"]?.try(&.as_a?) || [Support::JSONValue.presence(item["action"]?)].compact
          unless actions.last?.try { |action| Chat.item_type(action) } == SCREENSHOT
            actions += [json_value({type: SCREENSHOT})]
          end
          last = actions.size - 1
          actions.map_with_index do |action, index|
            id = index == last ? call_id : "#{call_id}#{ACTION_SEPARATOR}#{index}"
            ToolCall.new(provider_call_id: id, name: Chat.item_type(action), namespace: NAMESPACE,
              arguments: compact(action.as_h.reject("type")))
          end
        end

        def computer_action?(tool_call : ToolCall) : Bool
          tool_call.namespace == NAMESPACE
        end

        def computer_screenshot_call?(tool_call : ToolCall) : Bool
          computer_action?(tool_call) && tool_call.name == SCREENSHOT &&
            !tool_call.provider_call_id.to_s.includes?(ACTION_SEPARATOR)
        end

        # Only calls parsed from a computer_call answer as one: a computer
        # toolset turn of another provider replays as function calls. A
        # provider can reuse a call ID in a later turn, so membership is by
        # each turn's own calls.
        def computer_members(messages : Array(Message)) : Set(String?)
          members = Set(String?).new
          messages.each do |message|
            native = native_computer_call_ids(message)
            message.tool_calls.each do |call|
              members << call.id if computer_action?(call) && native.includes?(computer_call_id(call))
            end
          end
          members
        end

        def native_computer_call_ids(message : Message) : Array(String)
          items = message.raw_content.try(&.as_a?) || [] of JSON::Any
          items.compact_map { |item| Support::JSONValue.string?(item["call_id"]?) if computer_call?(item) }
        end

        def computer_call_id(call : ToolCall) : String?
          call.provider_call_id.to_s.split(ACTION_SEPARATOR).first?
        end

        def render_computer_result(message : Message, messages : Array(Message)) : Array(JSON::Any)
          return [] of JSON::Any if message.provider_call_id.to_s.includes?(ACTION_SEPARATOR)

          image = message.attachments.find { |attachment| attachment.type == "image" }
          items = [json_value({type: "computer_call_output", call_id: message.provider_call_id,
                               output: render_computer_screenshot(image)})]
          notes = [screenshot_note(message, image)].compact + computer_failures(message, messages)
          unless notes.empty?
            items << json_value({role: "user", content: [{type: "input_text", text: notes.join("\n")}]})
          end
          items
        end

        # A file store keeps a screenshot as a file the model can open, and
        # the result then holds a note naming it instead of the image.
        def screenshot_note(message : Message, image : Attachment?) : String?
          error = message.tool_error_message
          kept = message.attachments.select(&.text?).map(&.content)
          text = note_text([error || message.content] + kept)
          return "screenshot: #{text} No screenshot was taken." unless image || (!kept.empty? && !error)

          "screenshot: #{text}" unless text.empty?
        end

        def note_text(parts : Array(String?)) : String
          parts.map(&.to_s.strip).reject(&.empty?).join(' ')
        end

        def render_computer_screenshot(image : Attachment?) : Payload
          return json(type: "computer_screenshot", image_url: BLANK_SCREENSHOT) unless image

          screenshot = json(type: "computer_screenshot", image_url: image.url_or_data_uri)
          @provider.original_image_detail? ? screenshot.merge(json(detail: "original")) : screenshot
        end

        # A provider can reuse a call ID in a later turn, and a declined
        # screenshot is answered before the actions run, so the failures are
        # the results of this turn's own action calls, wherever they are.
        def computer_failures(screenshot : Message, messages : Array(Message)) : Array(String)
          batch = messages.find! { |message| message.tool_calls.key?(screenshot.tool_call_id) }
          prefix = "#{screenshot.provider_call_id}#{ACTION_SEPARATOR}"
          actions = {} of String? => ToolCall
          batch.tool_calls.each do |call|
            actions[call.id] = call if call.provider_call_id.to_s.starts_with?(prefix)
          end
          messages.compact_map do |result|
            next unless action = actions[result.tool_call_id]?

            result.tool_error_message.try { |error| "#{action.name}: #{error}" }
          end
        end
      end
    end
  end
end
