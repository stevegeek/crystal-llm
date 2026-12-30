# ported from lib/ruby_llm/protocols/deepgram/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Deepgram < Protocol
      # Model catalog for Deepgram. GET v1/models splits the catalog into
      # stt and tts groups, and names each entry twice: `name` is the short
      # name, such as the voice "zeus", while `canonical_name` is the id the
      # listen and speak endpoints accept.
      module Models
        def models_url : String
          "v1/models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          body = response.body

          %w[stt tts].flat_map do |group|
            rows = Support::JSONValue.dig?(body, group)
            listed = rows.nil? || rows.raw.nil? ? [] of JSON::Any : (rows.as_a? || [rows])
            listed.compact_map(&.as_h?).group_by { |data| model_id_of(data) }.map do |_, same|
              build_model(merge_language_rows(same), slug, group)
            end
          end
        end

        # Deepgram lists a model once per language it was trained on, so
        # nova-3-general arrives 146 times with a different language and
        # version each time. One model answers to that id, so the rows
        # collapse into it, carrying every language between them. Fields
        # the rows disagree on describe a single language rather than the
        # model, and are left out.
        def merge_language_rows(rows : Array(Payload)) : Payload
          languages = rows.flat_map { |row| Support::JSONValue.strings(row["languages"]?) }.uniq!.sort!
          merged = rows.first.merge({"languages" => Support::JSONValue.from(languages)})
          %w[version architecture].each do |key|
            merged.delete(key) unless rows.map { |row| row[key]? }.uniq!.size == 1
          end
          merged
        end

        def build_model(data : Payload, slug : String, group : String) : Model
          model_id = model_id_of(data).to_s
          transcription = group == "stt" && !model_id.starts_with?("flux-")
          modalities = if group == "stt"
                         Model::Modalities.new(input: %w[audio], output: %w[text])
                       else
                         Model::Modalities.new(input: %w[text], output: %w[audio])
                       end

          Model.build(
            id: model_id,
            name: model_id,
            provider: slug,
            family: Support::JSONValue.string?(data["architecture"]?),
            modalities: modalities,
            capabilities: transcription ? %w[transcription] : [] of String,
            pricing: Payload.new,
            metadata: build_metadata(data)
          )
        end

        def build_metadata(data : Payload) : Payload
          metadata = json(
            architecture: data["architecture"]?,
            languages: data["languages"]?,
            version: data["version"]?
          )
          name = Support::JSONValue.presence(data["name"]?)
          metadata["voice"] = name if name && name != data["canonical_name"]?
          data["metadata"]?.try(&.as_h?).try { |extra| metadata.merge!(extra) }
          compact(metadata)
        end

        private def model_id_of(data : Payload) : String?
          Support::JSONValue.string?(Support::JSONValue.presence(data["canonical_name"]?) || data["name"]?)
        end
      end
    end
  end
end
