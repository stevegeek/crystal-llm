# ported from lib/ruby_llm/test_helper/results.rb @ ruby_llm 2.3.0
require "random/secure"
require "./script"

module CrystalLLM
  module TestHelper
    # Builds what each stubbed operation returns.
    #
    # Divergence from ruby_llm: `FinishedJob`, a Struct there, is a Protocol,
    # which a job needs.
    #
    # :nodoc:
    module Results
      class FinishedJob < Protocol
        property video : Video? = nil

        def download_video(job : VideoJob) : Video
          @video || super
        end
      end

      def self.embedding(vectors : Array(Float64) | Array(Array(Float64)), text : Protocol::EmbeddingInput, *,
                         model : String?) : Embedding
        if text.is_a?(Array)
          vectors = Array.new(text.size) { vectors.as(Array(Float64)) } if vectors.is_a?(Array(Float64))
          unless vectors.size == text.size
            raise ArgumentError.new("stub_embed has #{vectors.size} vectors for #{text.size} texts")
          end
        end
        raw = case vectors
              in Array(Float64)        then Embedding.raw_vector(JSON.parse(vectors.to_json))
              in Array(Array(Float64)) then vectors.map { |vector| Embedding.raw_vector(JSON.parse(vector.to_json)) }
              end
        Embedding.new(vectors: raw, model: model)
      end

      def self.image(files : Attachment::Source | Array(Attachment::Source), *, model : String?, count : Int32? = nil) : Image | Array(Image)
        if files.is_a?(Array)
          images = files.map { |file| image(file, model) }
          return images if count.nil? || count == images.size

          raise ArgumentError.new("stub_paint has #{images.size} images for count: #{count}")
        end

        image = image(files, model)
        count && count > 1 ? Array.new(count, image) : image
      end

      private def self.image(file : Attachment::Source, model : String?) : Image
        attachment = Attachment.new(file)
        Image.new(data: attachment.encoded, mime_type: attachment.mime_type, model: model)
      end

      def self.speech(file : Attachment::Source, *, model : String?, voice : String? = nil, format : String? = nil,
                      on_chunk : Proc(SpeechChunk, Nil)? = nil) : Speech
        speech = Speech.new(data: content(Attachment.new(file)), model: model, voice: voice, format: format)
        on_chunk.try &.call(SpeechChunk.new(data: speech.data, format: speech.format, mime_type: speech.mime_type))
        speech
      end

      def self.transcription(text : String, *, model : String?, language : String? = nil,
                             on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : Transcription
        if on_chunk
          text.scan(/\S+\s*|\s+/) do |match|
            on_chunk.call(TranscriptionChunk.new(type: TranscriptionChunk::DELTA, delta: match[0]))
          end
          on_chunk.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: text))
        end
        Transcription.new(text: text, model: model, language: language)
      end

      def self.ocr(pages : String | Array(String), *, model : String?) : OCR
        pages = [pages] if pages.is_a?(String)
        OCR.new(pages: pages.map_with_index { |markdown, index| {"index" => index, "markdown" => markdown} }, model: model)
      end

      def self.moderation(verdict : Bool | String | Array(String), input : Protocol::ModerationInput, *,
                          model : String?) : Moderation
        categories = case verdict
                     in Bool          then [] of String
                     in String        then [verdict]
                     in Array(String) then verdict
                     end
        flagged = verdict == true || !categories.empty?
        inputs = input.is_a?(Array) ? input.size : 1
        results = Array.new({inputs, 1}.max) do
          Moderation::Result.new(flagged: flagged, categories: categories,
            category_scores: categories.to_h { |name| {name, 1.0} })
        end
        Moderation.new(id: "modr-#{Random::Secure.hex(4)}", model: model, results: results)
      end

      def self.rerank(scores : Array(Float64), documents : CrystalLLM::Rerank::Documents, *, model : String?,
                      top_n : Int32? = nil) : Rerank
        unless scores.size == documents.size
          raise ArgumentError.new("stub_rerank has #{scores.size} scores for #{documents.size} documents")
        end

        results = documents.map_with_index do |document, index|
          Rerank::Result.new(index: index, document: document, score: scores[index])
        end
        Rerank.new(results: results.sort_by { |result| -result.score }.first(top_n || results.size), model: model)
      end

      def self.judgment(answers : Hash(String, Script::Answer), questions : Hash(String, Judge::Question), *,
                        model : String?, model_info : Model?) : Judgment
        unknown = answers.keys - questions.values.map(&.name)
        unless unknown.empty?
          raise ArgumentError.new("stub_judge answers questions the judge doesn't ask: #{unknown.join(", ")}")
        end

        typed = questions.values.to_h { |question| {question.name, answer(answers[question.name]?, question)} }
        Judgment.new(answers: typed, model: model, model_info: model_info)
      end

      private def self.answer(value : Script::Answer, question : Judge::Question) : Judgment::Answer
        case question.type
        when "probability"
          raise ArgumentError.new("#{value.inspect} is not a probability of #{question.name}") if value.is_a?(String)

          Probability.new(probability: value || 0.0)
        when "choice" then choice(value, question)
        else               score(value || 0, question)
        end
      end

      private def self.choice(value : Script::Answer, question : Judge::Question) : Choice
        options = question.criteria_data.try(&.as_h?).try(&.keys) || [] of String
        picked = value.nil? ? options.first? : options.find { |option| option == value.to_s }
        raise ArgumentError.new("#{value.inspect} is not an option of #{question.name}") if picked.nil?

        Choice.new(choice: picked, probabilities: options.to_h { |option| {option, option == picked ? 1.0 : 0.0} },
          confidence: 1.0)
      end

      private def self.score(level : Float64 | Int32 | String, question : Judge::Question) : Score
        levels = question.criteria_data.try(&.as_a?) || [] of JSON::Any
        unless !level.is_a?(String) && levels.each_index.any? { |index| index == level }
          raise ArgumentError.new("#{question.name} has no level #{level.inspect}")
        end

        probabilities = {} of Int32 => Float64
        levels.each_index { |index| probabilities[index] = index == level ? 1.0 : 0.0 }
        Score.new(score: level, levels: levels, probabilities: probabilities, confidence: 1.0)
      end

      def self.video_job(file : Attachment::Source, *, provider : Provider, model : String?) : VideoJob
        attachment = Attachment.new(file)
        video = Video.new(data: content(attachment), mime_type: attachment.mime_type, model: model)
        protocol = FinishedJob.new(provider)
        protocol.video = video
        VideoJob.new(id: "video_#{Random::Secure.hex(4)}", protocol: protocol, model: model, status: :completed)
      end

      def self.research_job(report : String, *, provider : Provider, agent : String?) : ResearchJob
        ResearchJob.new(id: "research_#{Random::Secure.hex(4)}", provider: provider.slug, agent: agent,
          protocol: FinishedJob.new(provider), status: :completed,
          message: Message.new(role: :assistant, content: report))
      end

      private def self.content(attachment : Attachment) : String
        attachment.content || ""
      end
    end
  end
end
