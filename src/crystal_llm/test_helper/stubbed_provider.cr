# ported from lib/ruby_llm/test_helper/stubbed_provider.rb @ ruby_llm 2.3.0
require "./results"
require "./stray_request_error"

module CrystalLLM
  module TestHelper
    # Answers a provider's operations from the script, and records what was
    # requested.
    #
    # Divergences from ruby_llm: Crystal has no `Module#prepend`, so this is
    # the `Provider::Interceptor` that `Provider` consults, and `Provider`
    # itself skips the API key check, which some providers define for
    # themselves, while it is `#active?`. Each operation returns nil to let
    # the provider answer.
    #
    # :nodoc:
    class StubbedProvider < Provider::Interceptor
      STUBS = {
        "chat" => "stub_replies", "embed" => "stub_embed", "paint" => "stub_paint", "animate" => "stub_animate",
        "speak" => "stub_speak", "transcribe" => "stub_transcribe", "ocr" => "stub_ocr",
        "moderate" => "stub_moderate", "rerank" => "stub_rerank", "judge" => "stub_judge",
        "research" => "stub_research",
      }

      def active? : Bool
        Script.active?
      end

      def complete(provider : Provider, messages : Array(Message), *, model : Model,
                   on_chunk : Protocol::ChunkHandler?, **options) : Message?
        reply, settings = scripted(provider, "chat", messages, model.id, options) || return
        tool_call = reply.as?(ToolCall)
        text = tool_call ? "" : reply.to_s
        on_chunk.try { |handler| stream(text, settings, model, handler) }
        Message.new(role: :assistant, content: text, model: model.id, tool_calls: tool_call.try { |call| [call] },
          input_tokens: 1, output_tokens: 1, reported_cost: settings.cost)
      end

      def embed(provider : Provider, text : Protocol::EmbeddingInput, *, model : String?, **options) : Embedding?
        vectors, _ = scripted(provider, "embed", text, model, options) || return
        Results.embedding(vectors.as(Array(Float64) | Array(Array(Float64))), text, model: model)
      end

      def paint(provider : Provider, prompt : String, *, model : String?, **options) : Image | Array(Image) | Nil
        files, _ = scripted(provider, "paint", prompt, model, options) || return
        Results.image(files.as(Attachment::Source | Array(Attachment::Source)), model: model, count: options[:count])
      end

      def animate_later(provider : Provider, prompt : String?, *, model : String?, **options) : VideoJob?
        file, _ = scripted(provider, "animate", prompt, model, options) || return
        Script.remember(Results.video_job(file.as(Attachment::Source), provider: provider, model: model))
      end

      def find_video_job(id : String) : VideoJob?
        Script.job(id).as?(VideoJob)
      end

      def speak(provider : Provider, input : String, *, model : String?, on_chunk : Proc(SpeechChunk, Nil)?,
                **options) : Speech?
        file, _ = scripted(provider, "speak", input, model, options) || return
        Results.speech(file.as(Attachment::Source), model: model, voice: options[:voice], format: options[:format],
          on_chunk: on_chunk)
      end

      def transcribe(provider : Provider, audio_file : Protocol::FileSource, *, model : String?,
                     on_chunk : Proc(TranscriptionChunk, Nil)?, **options) : Transcription?
        text, _ = scripted(provider, "transcribe", audio_file, model, options) || return
        Results.transcription(text.to_s, model: model,
          language: Transcription.known_language(options[:language]), on_chunk: on_chunk)
      end

      def ocr(provider : Provider, file : Protocol::FileSource, *, model : String?, **options) : OCR?
        pages, _ = scripted(provider, "ocr", file, model, options) || return
        Results.ocr(pages.as(String | Array(String)), model: model)
      end

      def moderate(provider : Provider, input : Protocol::ModerationInput, *, model : String?,
                   **options) : Moderation?
        verdict, _ = scripted(provider, "moderate", input, model, options) || return
        Results.moderation(verdict.as(Bool | String | Array(String)), input, model: model)
      end

      def rerank(provider : Provider, query : String, documents : CrystalLLM::Rerank::Documents, *, model : String?,
                 **options) : Rerank?
        scores, _ = scripted(provider, "rerank", query, model, options.merge({documents: documents})) || return
        Results.rerank(scores.as(Array(Float64)), documents, model: model, top_n: options[:top_n])
      end

      def judge(provider : Provider, input : JSON::Any | String | Nil, *, model : Model?, model_id : String?,
                **options) : Judgment?
        answers, _ = scripted(provider, "judge", input, model_id, options) || return
        Results.judgment(answers.as(Hash(String, Script::Answer)), options[:questions], model: model_id,
          model_info: model)
      end

      def research_later(provider : Provider, prompt : String, **options) : ResearchJob?
        agent = options[:agent]
        report, _ = scripted(provider, "research", prompt, agent, options) || return
        Script.remember(Results.research_job(report.to_s, provider: provider, agent: agent))
      end

      def find_research_job(id : String) : ResearchJob?
        Script.job(id).as?(ResearchJob)
      end

      # Records the request and returns its scripted result, or nil when
      # nothing stubs the operation.
      private def scripted(provider : Provider, operation : String, input, model : String?,
                           options : NamedTuple) : {Script::Result, Script::Settings}?
        recorded = {} of String => Recorded
        options.each { |name, value| recorded[name.to_s] = Recorded.snapshot(value) }
        Script.record(Request.new(operation: operation, provider: provider.slug, model: model,
          input: Recorded.snapshot(input), options: recorded))
        scripted = Script.next_result(operation)
        unless scripted
          raise stray(provider, operation, model) if Script.strays_prevented?

          return
        end
        result = scripted.first
        raise result if result.is_a?(Exception)

        scripted
      end

      private def stray(provider : Provider, operation : String, model : String?) : StrayRequestError
        StrayRequestError.new("#{operation} would call #{provider.name} (#{model}) in a test that prevents stray " \
                              "requests. Stub it with #{STUBS[operation]}.")
      end

      private def stream(text : String, settings : Script::Settings, model : Model,
                         handler : Protocol::ChunkHandler) : Nil
        text.scan(/\S+\s*|\s+/) do |match|
          settings.interval.try { |interval| sleep interval }
          handler.call(Chunk.new(role: :assistant, content: match[0], model: model.id))
        end
      end
    end

    # Fails the requests of a provider connection.
    #
    # :nodoc:
    module StrayGuard
      def self.check(method : String, url : String, provider : Provider) : Nil
        return unless Script.strays_prevented?

        raise StrayRequestError.new("#{method.upcase} #{shown(url)} would reach #{provider.name} " \
                                    "in a test that prevents stray requests.")
      end

      # *url* without its query and fragment, nor the credentials of its host.
      def self.shown(url : String) : String
        url.sub(/[?#].*/m, "").sub(%r{\A([a-z][a-z0-9+.-]*://)[^/]*@}i, "\\1")
      end
    end

    # Fails the requests that go outside a provider connection.
    #
    # :nodoc:
    class StrayMiddleware < Transport::Middleware
      def initialize(@app : Transport::Middleware)
      end

      def call(env : Transport::Env) : Transport::Response
        if Script.strays_prevented?
          raise StrayRequestError.new("#{env.method.upcase} #{StrayGuard.shown(env.url.to_s)} would leave the process " \
                                      "in a test that prevents stray requests.")
        end

        @app.call(env)
      end
    end
  end

  Provider.interceptor = TestHelper::StubbedProvider.new

  # ruby_llm prepends `StrayGuard` and `StrayBasicGuard` to `Connection`;
  # here its methods are redefined over their previous definitions.
  class Transport::Connection
    private def instrument_request(method : String, url : String, &block : -> Response) : Response
      TestHelper::StrayGuard.check(method, url, @provider)
      previous_def(method, url, &block)
    end

    def self.basic(config : Configuration = CrystalLLM.config, *, read_timeout : Int32 | Float64 | Nil = nil,
                   & : Client::Builder ->) : Client
      previous_def(config, read_timeout: read_timeout) do |faraday|
        faraday.use TestHelper::StrayMiddleware
        yield faraday
      end
    end
  end
end
