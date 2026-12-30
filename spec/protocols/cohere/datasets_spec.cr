# ported from spec/ruby_llm/protocols/cohere/datasets_spec.rb @ ruby_llm 2.3.0.

require "../cohere_helper"
require "./avro_helper"

private def dataset(**attributes) : String
  {dataset: {id: "dataset_ruby", name: "ruby", created_at: "2026-09-07T13:00:00Z", dataset_type: "embed-input",
             validation_status: "validated", dataset_parts: [] of String}.merge(attributes)}.to_json
end

# Answers each path with the reply the block gives for it, and yields the
# provider and the requests.
private def with_cohere(routes : Proc(String, String, FakeLLM::Reply?),
                        & : CrystalLLM::Provider, Array(TransportSpec::Request), String ->) : Nil
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    base = "http://#{context.request.headers["Host"]}"
    reply = routes.call(context.request.resource, base) || FakeLLM.json(%({"message": "not found"}), status: 404)
    context.response.status_code = reply.status
    context.response.content_type = reply.content_type
    reply.headers.each { |name, value| context.response.headers[name] = value }
    context.response.write(reply.body.to_slice)
  end
  TransportSpec.with_server(handler) do |base, requests|
    yield CohereSpec.provider(CohereSpec.config(base)).as(CrystalLLM::Provider), requests, base
  end
end

private def binary(data : Bytes) : FakeLLM::Reply
  FakeLLM::Reply.new(body: String.new(data), content_type: "application/octet-stream")
end

private def datasets(provider) : CrystalLLM::Protocols::Cohere::Datasets
  CrystalLLM::Protocols::Cohere::Datasets.new(provider)
end

describe CrystalLLM::Protocols::Cohere::Datasets do
  it "uploads a dataset with query options and downloads original bytes without sending provider credentials" do
    content = %({"text":"Ruby"}\n)
    routes = ->(resource : String, base : String) do
      case resource
      when .starts_with?("/v1/datasets?") then FakeLLM.json(%({"id": "dataset_ruby"}))
      when "/v1/datasets/dataset_ruby" then FakeLLM.json(dataset(dataset_parts: [{
        name: "input.avro", url: "#{base}/storage/input.avro", original_url: "#{base}/storage/input.jsonl",
      }]))
      when "/storage/input.jsonl" then FakeLLM::Reply.new(body: content, content_type: "application/jsonl")
      end
    end

    with_cohere(routes) do |provider, requests, _base|
      file = provider.upload_file(IO::Memory.new(content), filename: "input.jsonl", purpose: "embed-input")

      upload = requests.first
      upload.method.should eq("POST")
      URI.parse(upload.resource).query_params.to_h
        .should eq({"name" => "input.jsonl", "type" => "embed-input", "keep_original_file" => "true"})
      upload.headers["Content-Type"].should start_with("multipart/form-data")
      upload.body.should contain(%(name="data"))
      upload.body.should contain(content)
      file.id.should eq("dataset_ruby")
      file.purpose.should eq("embed-input")
      file.filename.should eq("input.jsonl")
      file.mime_type.should eq("application/jsonl")
      file.downloadable.should be_true
      file.status.should eq("validated")
      file.created_at.should eq(Time.utc(2026, 9, 7, 13, 0, 0))

      provider.download_file(file.id).should eq(content)
      download = requests.select { |request| request.resource == "/storage/input.jsonl" }
      download.size.should eq(1)
      download.first.headers.has_key?("Authorization").should be_false
      requests.count(&.resource.starts_with?("/v1/datasets?")).should eq(1)
    end
  end

  it "sends provider options as query options" do
    routes = ->(resource : String, _base : String) do
      resource.starts_with?("/v1/datasets?") ? FakeLLM.json(%({"id": "dataset_ruby"})) : FakeLLM.json(dataset)
    end

    with_cohere(routes) do |provider, requests, _base|
      provider.upload_file(IO::Memory.new("{}"), filename: "input.jsonl", purpose: "embed-input",
        provider_options: JSON.parse(%({"keep_fields": "title", "skip_malformed_input": true})).as_h)

      params = URI.parse(requests.first.resource).query_params
      params["keep_fields"].should eq("title")
      params["skip_malformed_input"].should eq("true")
    end
  end

  it "decodes generated Avro parts in provider order and reports JSONL metadata" do
    routes = ->(resource : String, base : String) do
      case resource
      when "/v1/datasets/dataset_ruby" then FakeLLM.json(dataset(dataset_type: "embed-result", dataset_parts: [
        {index: 1, url: "#{base}/storage/second"}, {index: 0, url: "#{base}/storage/first"},
      ]))
      when "/storage/second" then binary(AvroSpec.text_file("second"))
      when "/storage/first"  then binary(AvroSpec.text_file("first"))
      end
    end

    with_cohere(routes) do |provider, _requests, _base|
      file = provider.find_file("dataset_ruby")

      file.filename.should eq("ruby.jsonl")
      file.mime_type.should eq("application/jsonl")
      file.purpose.should eq("embed-result")
      provider.download_file(file.id).lines.map { |line| JSON.parse(line) }
        .should eq([JSON.parse(%({"text": "first"})), JSON.parse(%({"text": "second"}))])
    end
  end

  it "names a dataset after its original file, and reports one without parts as not downloadable" do
    routes = ->(resource : String, base : String) do
      case resource
      when "/v1/datasets/csv" then FakeLLM.json(dataset(dataset_parts: [
        {url: "#{base}/storage/a.avro", original_url: "#{base}/storage/reviews.csv?signature=abc"},
      ]))
      when "/v1/datasets/empty" then FakeLLM.json(dataset)
      end
    end

    with_cohere(routes) do |provider, _requests, _base|
      provider.find_file("csv").filename.should eq("reviews.csv")
      provider.find_file("csv").mime_type.should eq("text/csv")
      provider.find_file("empty").downloadable.should be_false
    end
  end

  it "follows redirects from original and generated part URLs" do
    content = %({"text":"Ruby"}\n)
    routes = ->(resource : String, base : String) do
      case resource
      when "/v1/datasets/dataset_ruby" then FakeLLM.json(dataset(dataset_parts: [
        {url: "#{base}/storage/input.avro", original_url: "#{base}/storage/input.jsonl"},
      ]))
      when "/storage/input.jsonl", "/storage/input.avro"
        FakeLLM::Reply.new(status: 302, body: "Moved", headers: {"Location" => "#{base}#{resource}?signed=1"})
      when "/storage/input.jsonl?signed=1" then FakeLLM::Reply.new(body: content, content_type: "application/jsonl")
      when "/storage/input.avro?signed=1"  then binary(AvroSpec.text_file("Ruby"))
      end
    end

    with_cohere(routes) do |provider, _requests, _base|
      file = provider.find_file("dataset_ruby")

      provider.download_file(file.id).should eq(content)
      datasets(provider).records(file).should eq([JSON.parse(%({"text": "Ruby"}))])
    end
  end

  it "reports failed validation and bounds polling for pending datasets" do
    routes = ->(resource : String, _base : String) do
      case resource
      when "/v1/datasets/bad"     then FakeLLM.json(dataset(validation_status: "failed", validation_error: "Missing text"))
      when "/v1/datasets/pending" then FakeLLM.json(dataset(validation_status: "processing"))
      end
    end

    with_cohere(routes) do |provider, requests, base|
      expect_raises(CrystalLLM::Error, /failed validation: Missing text/) do
        datasets(provider).wait_for_validation("bad")
      end

      config = CohereSpec.config(base)
      config.request_timeout = 1
      expect_raises(CrystalLLM::Error, /timed out: pending/) do
        datasets(CohereSpec.provider(config)).wait_for_validation("pending")
      end
      requests.count(&.resource.ends_with?("/pending")).should eq(2)
    end
  end

  it "requires a purpose, and takes neither an expiry nor a URI" do
    protocol = datasets(CohereSpec.provider)

    expect_raises(ArgumentError, /require purpose/) do
      protocol.upload(IO::Memory.new("text"), filename: "text.jsonl")
    end
    protocol.rejected_options("upload").should eq(%w[expires_in uri])
    protocol.rejected_options("paint").should be_empty
  end
end
