# ported from lib/ruby_llm/mcp/input_required_error.rb @ ruby_llm 2.2.3
require "../input_required_error"

module CrystalLLM
  class MCP
    # Raised when a server needs input from the user and no
    # `MCP.before_input_request` callback answered. Rescue
    # `CrystalLLM::InputRequiredError` to catch a tool's own questions too.
    class InputRequiredError < CrystalLLM::InputRequiredError
    end
  end
end
