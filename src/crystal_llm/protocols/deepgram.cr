# ported from lib/ruby_llm/protocols/deepgram.rb @ ruby_llm 2.2.3
require "json"
require "uri"

module CrystalLLM
  module Protocols
    # The Deepgram API: speech to text on v1/listen, text to speech on
    # v1/speak, and the model catalog behind them. Deepgram has no embedding
    # or image endpoints, so those seams are left unimplemented. Chat is a
    # Chat Completions dialect, declared by the provider.
    #
    # Deepgram carries its request options in the query string rather than
    # the body, so `provider_options:` joins the query on both audio
    # operations.
    #
    # Divergences from ruby_llm:
    # - Inside this class `Models`, `Speech`, and `Transcription` name its
    #   mixins: the top-level types are written `CrystalLLM::Speech` and so on.
    # - Query parameters are a `Hash(String, JSON::Any)` with String keys; an
    #   Array value repeats its key.
    class Deepgram < Protocol
    end
  end
end

require "./deepgram/models"
require "./deepgram/speech"
require "./deepgram/transcription"
require "./deepgram/streaming_transcription"

module CrystalLLM
  module Protocols
    class Deepgram < Protocol
      include Deepgram::Models
      include Deepgram::Speech
      include Deepgram::Transcription
      include Deepgram::StreamingTranscription

      # Ruby's `URI.encode_www_form`: an Array value repeats its key.
      private def encode_query(params : Payload) : String
        URI::Params.build do |form|
          params.each do |name, value|
            (value.as_a? || [value]).each { |item| form.add(name, item.as_s? || item.to_json) }
          end
        end
      end
    end
  end
end
