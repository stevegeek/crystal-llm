# ported from lib/ruby_llm/providers/deepgram/chat.rb @ ruby_llm 2.2.3

module CrystalLLM
  module Providers
    class Deepgram < Provider
      # Deepgram's dialect of Chat Completions on POST /v1/think. It takes
      # the full history on each request and rejects any field it does not
      # list, including the prompt cache fields.
      module Chat
        def completion_url : String
          @provider.as(Providers::Deepgram).think_url
        end

        # Think-Fast rejects the developer role.
        private def render_role(role : String) : String
          role
        end

        private def openai_prompt_caching? : Bool
          false
        end
      end
    end
  end
end
