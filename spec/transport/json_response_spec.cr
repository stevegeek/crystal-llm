# ported from spec/ruby_llm/transport/json_response_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/transport_helpers"

private def response_for(body : String?, content_type : String? = "application/json", status : Int32 = 200,
                         *, preserve_raw : Bool = false, raw : Bool = false) : CrystalLLM::Transport::Response
  app = SpecApp.new do |env, _|
    env.status = status
    headers = HTTP::Headers.new
    headers["Content-Type"] = content_type if content_type
    env.response_headers = headers
    env.body = JSON::Any.new(body)
    env.response
  end
  env = TransportSpec.env
  env.request.raw_body = raw
  CrystalLLM::Transport::JsonResponse.new(app, preserve_raw: preserve_raw).call(env)
end

describe CrystalLLM::Transport::JsonResponse do
  it "decodes JSON responses with string keys" do
    response_for(%({"content":"Hello"})).body.should eq(JSON.parse(%({"content":"Hello"})))
  end

  it "decodes JSON media types with a suffix and charset" do
    response = response_for(%({"content":"Hello"}), "application/problem+json; charset=utf-8")

    response.body["content"].should eq("Hello")
  end

  it "decodes a JSON array" do
    response_for(%([{"id":"gpt-5.6-luna"}])).body[0]["id"].should eq("gpt-5.6-luna")
  end

  it "parses a completed response's body in place with on_complete" do
    env = TransportSpec.env
    env.status = 200
    headers = HTTP::Headers.new
    headers["Content-Type"] = "application/json"
    env.response_headers = headers
    env.body = JSON::Any.new(%({"content":"Hello"}))
    CrystalLLM::Transport::JsonResponse.new(SpecApp.new { |done, _| done.response }).on_complete(env)

    env.body.should eq(JSON.parse(%({"content":"Hello"})))
  end

  it "returns JSON null for an empty response" do
    response_for("").body.raw.should be_nil
  end

  it "returns JSON null for a whitespace-only response" do
    response_for(" \n").body.raw.should be_nil
  end

  it "preserves a null body for a response without content" do
    response_for(nil, status: 204).body.raw.should be_nil
  end

  it "wraps malformed JSON in an Error" do
    error = expect_raises(CrystalLLM::Error, "The response body is not valid JSON") do
      response_for("{", preserve_raw: true)
    end
    error.cause.should be_a(JSON::ParseException)
    error.response.not_nil!.body.should eq("{")
    error.response.not_nil!.env.raw_body.should eq("{")
  end

  it "wraps invalid UTF-8 responses in an Error" do
    expect_raises(CrystalLLM::Error, "The response body is not valid JSON") do
      response_for(String.new(Bytes[0x22, 0xFF, 0x22]))
    end
  end

  it "leaves non-JSON responses unparsed" do
    body = %({"content":"Hello"})

    response_for(body, "text/plain").body.should eq(body)
  end

  it "leaves responses without a content type unparsed" do
    body = %({"content":"Hello"})

    response_for(body, nil).body.should eq(body)
  end

  it "leaves streaming responses unparsed" do
    body = "data: {\"content\":\"Hello\"}\n\n"

    response_for(body, "text/event-stream").body.should eq(body)
  end

  it "leaves a response the request asked for raw unparsed" do
    body = %({"content":"Hello"})

    response_for(body, raw: true).body.should eq(body)
  end

  it "preserves the original response when requested" do
    body = %({"content":"Hello"})
    response = response_for(body, preserve_raw: true)

    response.body["content"].should eq("Hello")
    response.env.raw_body.should eq(body)
  end
end
