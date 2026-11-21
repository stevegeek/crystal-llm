# ported from lib/ruby_llm/progress.rb @ ruby_llm 2.2.3
module CrystalLLM
  # Progress a tool or an MCP server reports while it works. A Tool reports
  # it with `Tool#progress`; `Chat#after_tool_progress` and
  # `MCP.after_progress` callbacks receive it.
  #
  #     chat.after_tool_progress do |tool_call, progress|
  #       puts "#{tool_call.name}: #{progress.message} #{progress.value}/#{progress.total}"
  #     end
  class Progress
    include Support::Inspectable

    # How much work is done, or nil when only a message was reported. It only
    # grows, but its unit is the reporter's.
    getter value : Int64 | Float64 | Nil

    # How much work there is in total, or nil when the reporter does not know.
    getter total : Int64 | Float64 | Nil

    # What the tool or server is doing, or nil.
    getter message : String?

    # :nodoc:
    def initialize(*, value : Number? = nil, total : Number? = nil, message : String? = nil)
      @value = normalize(value)
      @total = normalize(total)
      @message = message
    end

    # Returns the share of work done, from 0.0 to 1.0, or nil without a value
    # and a total.
    def fraction : Float64?
      value = @value
      total = @total
      value.to_f64 / total if value && total && total > 0
    end

    private def inspect_attributes
      {value: value, total: total, message: message}
    end

    private def normalize(number : Number?) : Int64 | Float64 | Nil
      case number
      when Int   then number.to_i64
      when Float then number.to_f64
      end
    end
  end
end
