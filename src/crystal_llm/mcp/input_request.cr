# ported from lib/ruby_llm/mcp/input_request.rb @ ruby_llm 2.3.0
require "../question"

module CrystalLLM
  class MCP
    # A server's question to the person, the same Question a tool asks with
    # `Tool#ask`, under its 2.1 name.
    alias InputRequest = CrystalLLM::Question
  end
end
