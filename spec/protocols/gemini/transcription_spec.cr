# ported from spec/ruby_llm/protocols/gemini/transcription_spec.rb @ ruby_llm 2.3.0.
#
# The audio is held in memory rather than read from a fixture file.

require "../../spec_helper"
require "../../support/gemini_provider"

# Reads the private payload builder.
private class TranscriptionSpecProtocol < CrystalLLM::Protocols::Gemini
  def transcription_payload(attachment : CrystalLLM::Attachment, *, language : CrystalLLM::Transcription::Language?,
                            format : String? = nil,
                            prompt : String? = nil, temperature : Float64? = nil) : JSON::Any
    JSON::Any.new(render_transcription_payload(attachment, language: language, format: format, prompt: prompt,
      temperature: temperature))
  end

  def model_transcription_url(model : String?) : String
    transcription_url(model)
  end
end

# Keeps every finished usage entry.
private class TranscriptionSpecLedger < CrystalLLM::Accounting::Usage::Ledger
  getter entries = [] of CrystalLLM::Accounting::Usage::Entry

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end

private MODEL = "gemini-2.5-flash"

private def protocol : TranscriptionSpecProtocol
  TranscriptionSpecProtocol.new(GeminiSpec.provider, GeminiSpec.model)
end

private def audio(filename : String = "ruby.wav") : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("RIFF$\u0000\u0000\u0000WAVEfmt "), filename: filename)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def parse(body : String) : CrystalLLM::Transcription
  protocol.parse_transcription_response(GeminiSpec.response(json(body)), model: MODEL)
end

private USAGE = %({"promptTokenCount": 133, "totalTokenCount": 133, "promptTokensDetails": [
  {"modality": "TEXT", "tokenCount": 14}, {"modality": "AUDIO", "tokenCount": 119}]})

describe CrystalLLM::Protocols::Gemini::Transcription do
  describe "#render_transcription_payload" do
    it "sends the audio inline with the default prompt" do
      payload = protocol.transcription_payload(audio, language: nil)

      parts = payload["contents"][0]["parts"]
      parts[0]["text"].should eq(CrystalLLM::Protocols::Gemini::Transcription::DEFAULT_PROMPT)
      parts[1]["inline_data"]["mime_type"].should eq("audio/wav")
      payload["generationConfig"].should eq(json(%({"responseMimeType": "text/plain"})))
    end

    it "asks for a language and appends a custom prompt" do
      payload = protocol.transcription_payload(audio, language: "Italian", prompt: "Keep the punctuation.")

      payload["contents"][0]["parts"][0]["text"].should eq(
        "#{CrystalLLM::Protocols::Gemini::Transcription::DEFAULT_PROMPT} Respond in the Italian language. " \
        "Keep the punctuation."
      )
    end

    it "passes the requested format and temperature through" do
      payload = protocol.transcription_payload(audio, language: nil, format: "application/json", temperature: 0.2)

      payload["generationConfig"].should eq(json(%({"responseMimeType": "application/json", "temperature": 0.2})))
    end

    it "refuses an attachment that is not audio" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("not audio"), filename: "notes.txt")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        protocol.transcription_payload(attachment, language: nil)
      end
    end

    # Carried over from the 1.16 specs.
    it "renders one user turn and reads the audio type from its file name" do
      payload = protocol.transcription_payload(audio("clip.mp3"), language: nil)

      payload["contents"].as_a.size.should eq(1)
      payload["contents"][0]["role"].should eq("user")
      payload["contents"][0]["parts"][1]["inline_data"]["mime_type"].should eq("audio/mpeg")
    end
  end

  describe "#transcribe" do
    it "sends audio given as an attachment" do
      attachment = audio
      body = %({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}]})

      GeminiSpec.with_server(FakeLLM.json(body)) do |provider, requests|
        provider.transcribe(attachment, model: GeminiSpec.model(MODEL), language: nil)

        sent = JSON.parse(requests.first.body)
        sent["contents"][0]["parts"][1]["inline_data"]["data"].should eq(attachment.encoded)
      end
    end

    it "counts cached input apart from the rest" do
      body = %({"candidates": [{"content": {"parts": [{"text": "Ruby is fun"}]}}],
        "usageMetadata": {"promptTokenCount": 1000, "cachedContentTokenCount": 900, "candidatesTokenCount": 4}})

      GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _requests|
        tokens = provider.transcribe(audio, model: GeminiSpec.model(MODEL), language: nil).tokens

        tokens.input.should eq(100)
        tokens.cache_read.should eq(900)
        tokens.output.should eq(4)
      end
    end

    # Additions: the operation through the provider and a local server.
    it "posts to the model's generateContent and merges the provider options" do
      body = %({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}],
        "usageMetadata": {"promptTokenCount": 7, "candidatesTokenCount": 1}})

      GeminiSpec.with_server(FakeLLM.json(body)) do |provider, requests|
        transcription = provider.transcribe(audio, model: GeminiSpec.model(MODEL), language: "German",
          format: "text/plain", temperature: 0.5,
          provider_options: {"generationConfig" => json(%({"topK": 3}))})

        requests.size.should eq(1)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1beta/models/gemini-2.5-flash:generateContent")
        sent = JSON.parse(requests.first.body)
        sent["contents"][0]["parts"][0]["text"].as_s.should contain("Respond in the German language.")
        sent["generationConfig"].should eq(json(%({"responseMimeType": "text/plain", "temperature": 0.5,
          "topK": 3})))
        transcription.text.should eq("Hi")
        transcription.model.should eq(MODEL)
        transcription.tokens.input.should eq(7)
        transcription.tokens.output.should eq(1)
      end
    end

    it "transcribes audio given as a path" do
      tempfile = File.tempfile("speech", ".wav") { |file| file.print("RIFF fake") }
      body = %({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}]})

      begin
        GeminiSpec.with_server(FakeLLM.json(body)) do |provider, requests|
          provider.transcribe(tempfile.path, model: GeminiSpec.model(MODEL), language: nil).text.should eq("Hi")

          sent = JSON.parse(requests.first.body)
          Base64.decode_string(sent["contents"][0]["parts"][1]["inline_data"]["data"].as_s).should eq("RIFF fake")
        end
      ensure
        tempfile.delete
      end
    end

    it "rejects speaker names and references" do
      GeminiSpec.with_server(FakeLLM.json("{}")) do |provider, requests|
        expect_raises(ArgumentError, /does not accept speaker_names/) do
          provider.transcribe(audio, model: GeminiSpec.model(MODEL), language: nil, speaker_names: ["Ann"])
        end
        requests.should be_empty
      end
      protocol.rejected_options("transcribe").should eq(%w[speaker_names speaker_references])
      protocol.rejected_options("paint").should be_empty
    end

    it "does not stream a transcription" do
      GeminiSpec.with_server(FakeLLM.json("{}")) do |provider, requests|
        expect_raises(CrystalLLM::Error, /doesn't support streaming transcription/) do
          provider.transcribe(audio, model: GeminiSpec.model(MODEL), language: nil) { |_chunk| }
        end
        requests.should be_empty
      end
    end

    it "accounts for the tokens of a blocked transcription" do
      ledger = TranscriptionSpecLedger.new
      CrystalLLM::Accounting::Usage.ledger = ledger
      body = %({"promptFeedback": {"blockReason": "SAFETY"}, "usageMetadata": {"promptTokenCount": 133}})

      GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _|
        expect_raises(CrystalLLM::ContentFilterError, "Gemini blocked the transcription: SAFETY") do
          provider.transcribe(audio, model: GeminiSpec.model(MODEL), language: nil)
        end
      end

      ledger.entries.size.should eq(1)
      ledger.entries.first.operation.should eq("transcription")
      ledger.entries.first.tokens.input.should eq(133)
      ledger.entries.first.tokens.output.should eq(0)
    end

    it "builds the generateContent path of a model" do
      protocol.model_transcription_url(MODEL).should eq("models/gemini-2.5-flash:generateContent")
    end
  end

  describe "#parse_transcription_response" do
    it "joins the text parts and reads the token counts" do
      transcription = parse(%({"candidates": [{"content": {"parts": [{"text": "Ruby "}, {"text": "is fun"}]}}],
        "usageMetadata": {"promptTokenCount": 12, "candidatesTokenCount": 4}}))

      transcription.text.should eq("Ruby is fun")
      transcription.model.should eq("gemini-2.5-flash")
      transcription.tokens.input.should eq(12)
      transcription.tokens.output.should eq(4)
    end

    it "leaves thought parts out of the transcript" do
      transcription = parse(%({"candidates": [{"content": {"parts": [
        {"text": "The speaker greets someone.", "thought": true}, {"text": "Ruby is fun"}]}}]}))

      transcription.text.should eq("Ruby is fun")
    end

    it "leaves the text nil when the response is not a JSON object" do
      response = GeminiSpec.response("not a hash")

      protocol.parse_transcription_response(response, model: MODEL).text.should be_nil
    end

    it "leaves the text nil when the candidate carries no text parts" do
      parse(%({"candidates": [{"content": {"parts": [{"inlineData": {}}]}}]})).text.should be_nil
      parse(%({"candidates": [{"content": {}}]})).text.should be_nil
    end

    it "leaves the token counts nil when the response carries no usage" do
      transcription = parse(%({"candidates": [{"content": {"parts": [{"text": "hi"}]}}]}))

      transcription.tokens.input.should be_nil
      transcription.tokens.output.should be_nil
    end

    it "raises with the block reason when Gemini blocks the audio prompt" do
      body = %({"promptFeedback": {"blockReason": "SAFETY"}, "usageMetadata": #{USAGE},
        "modelVersion": "gemini-3.8-flash", "responseId": "b2WsavzrBt3ZxN8PmJyl6Aw"})

      error = expect_raises(CrystalLLM::ContentFilterError, "Gemini blocked the transcription: SAFETY") do
        parse(body)
      end
      error.response.not_nil!.body.should eq(json(body))
    end

    it "raises with the finish reason when Gemini blocks the transcript" do
      body = %({"candidates": [{"finishReason": "SAFETY", "index": 0, "safetyRatings": [
          {"category": "HARM_CATEGORY_HATE_SPEECH", "probability": "NEGLIGIBLE"},
          {"category": "HARM_CATEGORY_HARASSMENT", "probability": "MEDIUM", "blocked": true}]}],
        "usageMetadata": #{USAGE}, "modelVersion": "gemini-3.8-flash"})

      expect_raises(CrystalLLM::ContentFilterError, "Gemini blocked the transcription: SAFETY") { parse(body) }
    end

    it "raises when Gemini returns no candidates" do
      expect_raises(CrystalLLM::ContentFilterError, "Gemini blocked the transcription") do
        parse(%({"usageMetadata": #{USAGE}, "modelVersion": "gemini-3.8-flash"}))
      end
    end

    it "returns an empty transcript for silent audio" do
      body = %({"candidates": [{"content": {"role": "model", "parts": [{"text": ""}]}, "finishReason": "STOP",
        "index": 0}], "usageMetadata": #{USAGE}, "modelVersion": "gemini-3.8-flash"})

      parse(body).text.should eq("")
    end

    it "keeps the text a blocked transcript already carries" do
      body = %({"candidates": [{"content": {"role": "model", "parts": [{"text": "Guten Tag"}]},
        "finishReason": "SAFETY", "index": 0}], "usageMetadata": #{USAGE}, "modelVersion": "gemini-3.8-flash"})

      parse(body).text.should eq("Guten Tag")
    end

    # Carried over from the 1.16 specs.
    it "counts thinking tokens as output" do
      transcription = parse(%({"candidates": [{"content": {"parts": [{"text": "hello"}]}}],
        "usageMetadata": {"promptTokenCount": 11, "candidatesTokenCount": 3, "thoughtsTokenCount": 2}}))

      transcription.tokens.input.should eq(11)
      transcription.tokens.output.should eq(5)
    end
  end
end
