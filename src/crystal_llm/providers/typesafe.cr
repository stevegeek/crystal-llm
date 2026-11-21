# ported from lib/ruby_llm/providers/typesafe.rb @ ruby_llm 2.2.3
require "../protocols/system_one"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option typesafe_api_key
  nilable_string_option typesafe_api_base
  nilable_string_option typesafe_protocol
end

module CrystalLLM
  module Providers
    # Connects TypeSafe's judgment models to CrystalLLM.
    class TypeSafe < Provider
      protocol :system_one, Protocols::SystemOne

      def api_base : String
        configured_api_base("typesafe_api_base", "https://api.typesafe.ai", endpoints: /\/v1\/systemone\z/)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.typesafe_api_key}"}
      end

      def parse_error(response : Transport::Response) : String?
        Protocols::SystemOne.new(self).parse_error_response(response) || super
      end

      def self.configuration_options : Array(String)
        %w[typesafe_api_key typesafe_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[typesafe_api_key]
      end
    end
  end

  Provider.register :typesafe, Providers::TypeSafe
end
