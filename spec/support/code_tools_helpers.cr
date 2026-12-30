# Helpers for the specs of code that calls a chat's tools on the provider's
# servers.
require "./recorded_chat"
require "./transport_helpers"

module CodeToolsSpec
  # Marks the running example pending until *provider*'s protocol declares
  # tools for the code it runs: it arrives with that protocol's own port.
  def self.needs!(provider : String) : Nil
    ported = case provider
             when "anthropic" then {{ CrystalLLM::Protocols::Anthropic.methods.any? { |method| method.name == "render_code_tools" } }}
             when "openai"    then {{ CrystalLLM::Protocols::Responses.methods.any? { |method| method.name == "render_code_tools" } }}
             else                  true
             end
    pending!("the #{provider} protocol does not declare tools for code yet") unless ported
  end

  # The live examples' tool.
  class LiveInventory < CrystalLLM::Tool
    def self.tool_name : String
      "get_inventory"
    end

    description "Returns a JSON object with sku (string) and available_units (number)."
    parameter :sku, description: "The SKU"

    def execute(sku : String)
      {sku: sku, available_units: {"sku_123" => 42, "sku_456" => 17}.fetch(sku, 0)}
    end
  end

  LIVE_PROMPT = "Write one program that calls get_inventory for sku_123 and sku_456 and adds up " \
                "available_units. Reply with the total only."
end
