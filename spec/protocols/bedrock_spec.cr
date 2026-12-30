# ported from spec/ruby_llm/protocols/bedrock/{files,guardrails,rerank,async_videos}_spec.rb,
# spec/ruby_llm/protocols/converse/batches_spec.rb, spec/ruby_llm/protocols/invoke_model/embedding_batches_spec.rb,
# and the batch examples of spec/ruby_llm/providers/bedrock/anthropic_spec.rb @ ruby_llm 2.3.0
#
# S3 is an in-memory store on a local server (`BedrockSpec::S3`), where
# ruby_llm stubs the aws-sdk-s3 client; the control plane is the same server.
require "../spec_helper"
require "../support/bedrock_provider"
require "../support/fake_operations"

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def h(text : String) : CrystalLLM::Protocol::Payload
  BedrockSpec.h(text)
end

private def bedrock(base : String? = nil, *, region : String = "us-east-1") : CrystalLLM::Providers::Bedrock
  config = BedrockSpec.config(base, region: region, max_retries: 0)
  config.bedrock_batch_s3_uri = "s3://crystal-llm-test/batches/"
  config.bedrock_batch_role_arn = "arn:aws:iam::123456789012:role/batch"
  config.bedrock_guardrail_id = "test-guardrail"
  config.bedrock_guardrail_version = "1"
  config.bedrock_video_s3_uri = "s3://crystal-llm-test/videos/out"
  BedrockSpec.provider(config)
end

private def job(arn : String, status : String, type : String, model : String, output : String? = nil) : String
  data = {jobArn: arn, status: status, modelInvocationType: type, modelId: model, jobName: "job"}.to_json
  output ? JSON.parse(data).as_h.merge({"outputDataConfig" => j({s3OutputDataConfig: {s3Uri: output}}.to_json)}).to_json : data
end

# Drops the connection with the response unfinished.
private def drop(context : HTTP::Server::Context) : Nil
  context.response.headers["Transfer-Encoding"] = "chunked"
  context.response.upgrade(&.close)
end

private CONVERSE_ANSWER = %({"output": {"message": {"role": "assistant", "content": [{"text": "Hi"}]}}, "stopReason": "end_turn",
  "usage": {"inputTokens": 3, "outputTokens": 1}})

private ANTHROPIC_ANSWER = %({"id": "msg_1", "type": "message", "role": "assistant", "model": "claude-sonnet-5-5",
  "stop_reason": "end_turn", "content": [{"type": "text", "text": "Hi"}], "usage": {"input_tokens": 3, "output_tokens": 1}})

describe CrystalLLM::Protocols::Bedrock::Files do
  it "puts the file under the configured prefix, or an explicit destination and content type" do
    s3 = BedrockSpec::S3.new
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      provider = bedrock
      file = provider.upload_file(IO::Memory.new(%({"a":1})), filename: "batch.jsonl")

      file.uri.to_s.should match(/\As3:\/\/crystal-llm-test\/batches\/crystal_llm_uploads\/[0-9a-f]{16}\/batch\.jsonl\z/)
      file.id.should eq(file.uri)
      file.filename.should eq("batch.jsonl")
      file.byte_size.should eq(7)
      file.mime_type.should eq("application/jsonl")
      s3.objects.values.first.should eq({ %({"a":1}), "application/jsonl" })
      s3.requests.first.headers["Authorization"].should contain("/us-east-1/s3/aws4_request")

      other = provider.upload_file(IO::Memory.new("x"), filename: "in.jsonl", uri: "s3://other/in.jsonl",
        content_type: "text/plain", provider_options: h(%({"server_side_encryption": "aws:kms", "metadata": {"run": "1"}})))
      other.uri.should eq("s3://other/in.jsonl")
      other.mime_type.should eq("text/plain")
      s3.requests.last.headers["x-amz-server-side-encryption"].should eq("aws:kms")
      s3.requests.last.headers["x-amz-meta-run"].should eq("1")
      s3.objects["other/in.jsonl"].should eq({"x", "text/plain"})
    end
  end

  it "passes options to PutObject without touching the object itself" do
    s3 = BedrockSpec::S3.new
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      bedrock.upload_file(IO::Memory.new("x"), filename: "a.txt", uri: "s3://bucket/a.txt",
        provider_options: h(%({"storage_class": "STANDARD_IA", "bucket": "b", "key": "k", "body": "replaced",
                               "content_type": "image/png"})))

      s3.objects.should eq({"bucket/a.txt" => {"x", "text/plain"}})
      s3.requests.last.headers["x-amz-storage-class"].should eq("STANDARD_IA")
      expect_raises(ArgumentError, "unexpected value at params[:unknown]") do
        bedrock.upload_file(IO::Memory.new("x"), filename: "a.txt", uri: "s3://bucket/a.txt",
          provider_options: h(%({"unknown": 1})))
      end
    end
  end

  it "keeps spaces, non-ASCII, and URI delimiters in the object key" do
    s3 = BedrockSpec::S3.new
    names = ["Q3 report.jsonl", "résumé.jsonl", "a#1.jsonl", "what?.jsonl", "my_file[1].jsonl"]
    names.each { |name| s3.objects["bucket/out/#{name}"] = {name, "application/jsonl"} }
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      names.each { |name| bedrock.download_file("s3://bucket/out/#{name}").should eq(name) }
    end
  end

  it "requires a configured bucket prefix and an s3 destination, and rejects options S3 cannot carry" do
    config = BedrockSpec.config
    provider = BedrockSpec.provider(config)
    expect_raises(CrystalLLM::ConfigurationError, /Set bedrock_batch_s3_uri to an s3:\/\/ bucket prefix/) do
      provider.upload_file(IO::Memory.new("x"), filename: "batch.jsonl")
    end
    expect_raises(ArgumentError, /Expected an s3:\/\/ URI, got: https:\/\/example.test\/x/) do
      provider.upload_file(IO::Memory.new("x"), filename: "batch.jsonl", uri: "https://example.test/x")
    end
    expect_raises(ArgumentError, /does not accept purpose/) do
      provider.upload_file(IO::Memory.new("x"), filename: "batch.jsonl", purpose: "batch")
    end
  end

  it "reads the object metadata and body, and pages through every object under a prefix" do
    s3 = BedrockSpec::S3.new
    s3.objects["crystal-llm-test/batches/out.jsonl"] = {"contents", "application/jsonl"}
    s3.objects["crystal-llm-test/batches/a b.jsonl"] = {"x", "application/jsonl"}
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      provider = bedrock
      file = provider.find_file("s3://crystal-llm-test/batches/out.jsonl")

      file.filename.should eq("out.jsonl")
      file.byte_size.should eq(8)
      file.created_at.should eq(BedrockSpec::NOW)
      file.mime_type.should eq("application/jsonl")
      provider.download_file("s3://crystal-llm-test/batches/out.jsonl").should eq("contents")
      provider.list_file_uris("s3://crystal-llm-test/batches/").sort
        .should eq(["s3://crystal-llm-test/batches/a b.jsonl", "s3://crystal-llm-test/batches/out.jsonl"])
      expect_raises(CrystalLLM::Error, /S3 GetObject failed with status 404: NoSuchKey/) do
        provider.download_file("s3://crystal-llm-test/batches/missing")
      end
    end
  end

  it "follows the continuation token of a listing that is cut short" do
    s3 = BedrockSpec::S3.new
    s3.page_size = 1
    %w[a b c].each { |name| s3.objects["crystal-llm-test/batches/#{name}.jsonl"] = {name, "application/jsonl"} }
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      bedrock.list_file_uris("s3://crystal-llm-test/batches/")
        .should eq(%w[a b c].map { |name| "s3://crystal-llm-test/batches/#{name}.jsonl" })
      s3.requests.map { |request| URI.parse(request.resource).query_params["continuation-token"]? }
        .should eq([nil, "token-1", "token-2"])
    end
  end

  it "lists the objects under a prefix as uploaded files, the configured one by default" do
    s3 = BedrockSpec::S3.new
    s3.objects["crystal-llm-test/batches/batch.jsonl"] = {"contents", "application/jsonl"}
    s3.objects["crystal-llm-test/in/other.jsonl"] = {"x", "application/jsonl"}
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      files = CrystalLLM::Protocols::Bedrock::Files.new(bedrock)
      files.rejected_options("list").should be_empty
      files.rejected_options("upload").should eq(%w[purpose expires_in])
      files.rejected_options("download").should be_empty

      listed = files.list.to_a
      listed.size.should eq(1)
      file = listed.first
      file.id.should eq("s3://crystal-llm-test/batches/batch.jsonl")
      file.uri.should eq("s3://crystal-llm-test/batches/batch.jsonl")
      file.provider.should eq("bedrock")
      file.filename.should eq("batch.jsonl")
      file.byte_size.should eq(8)
      file.created_at.should eq(BedrockSpec::NOW)

      files.list(uri: "s3://crystal-llm-test/in/").map(&.filename).to_a.should eq(["other.jsonl"])
    end
  end

  it "deletes the object" do
    s3 = BedrockSpec::S3.new
    s3.objects["crystal-llm-test/in/batch.jsonl"] = {"x", "application/jsonl"}
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      CrystalLLM::Protocols::Bedrock::Files.new(bedrock).delete("s3://crystal-llm-test/in/batch.jsonl")

      s3.requests.last.method.should eq("DELETE")
      s3.objects.should be_empty
    end
  end

  it "signs S3 requests with the static credentials, session token included" do
    s3 = BedrockSpec::S3.new
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      provider = bedrock
      provider.config.bedrock_session_token = "token"
      provider.upload_file(IO::Memory.new("x"), filename: "in.jsonl", uri: "s3://bucket/in.jsonl")

      s3.requests.last.headers["Authorization"].should contain("Credential=key/")
      s3.requests.last.headers["Authorization"].should contain("/us-east-1/s3/aws4_request")
      s3.requests.last.headers["X-Amz-Security-Token"].should eq("token")
    end
  end

  it "signs S3 requests with a credential provider in place of the static keys" do
    s3 = BedrockSpec::S3.new
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      provider = bedrock
      provider.config.bedrock_credential_provider = BedrockSpec::Credentials.new(BedrockSpec.credentials)
      provider.upload_file(IO::Memory.new("x"), filename: "in.jsonl", uri: "s3://bucket/in.jsonl")

      s3.requests.last.headers["Authorization"].should contain("Credential=provider-key/")
      s3.requests.last.headers["X-Amz-Security-Token"].should eq("provider-token")
    end
  end
end

describe "Bedrock batches" do
  describe CrystalLLM::Protocols::Converse::Batches do
    it "uploads JSONL to S3 and creates a model invocation job" do
      s3 = BedrockSpec::S3.new
      arn = "arn:aws:bedrock:us-east-1:123456789012:model-invocation-job/abc"
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        body = context.request.method == "POST" ? %({"jobArn": "#{arn}"}) : job(arn, "Submitted", "Converse", "amazon.nova-2-lite-v1:0")
        TransportSpec.json(context, 200, body)
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, requests|
        provider = bedrock(base)
        payload = provider.render([BedrockSpec.user("Hi")], tools: BedrockSpec.tools, temperature: nil,
          model: BedrockSpec.model("amazon.nova-2-lite-v1:0"))
        batch = provider.create_batch([{"custom_id" => JSON::Any.new("0"), "model" => JSON::Any.new("amazon.nova-2-lite-v1:0"),
                                        "payload" => JSON::Any.new(payload)}])

        batch["id"].should eq(arn)
        batch["raw_status"].should eq("Submitted")
        batch["completed"].should eq(false)
        batch["batch_protocol"].should eq("converse")
        key, object = s3.objects.first
        key.should match(/\Acrystal-llm-test\/batches\/crystal_llm_batches\/[0-9a-f]{16}\/input\.jsonl\z/)
        JSON.parse(object[0]).should eq(j({recordId: "0", modelInput: payload}.to_json))
        submission = JSON.parse(requests.first.body)
        requests.first.resource.should eq("/model-invocation-job")
        submission["modelInvocationType"].should eq("Converse")
        submission["roleArn"].should eq("arn:aws:iam::123456789012:role/batch")
        submission["modelId"].should eq("amazon.nova-2-lite-v1:0")
        submission["jobName"].as_s.should match(/\Acrystal-llm-[0-9a-f]{16}\z/)
        submission["clientRequestToken"].should eq(Digest::SHA256.hexdigest("s3://#{key}"))
        submission.dig("inputDataConfig", "s3InputDataConfig", "s3Uri").should eq("s3://#{key}")
        submission.dig("outputDataConfig", "s3OutputDataConfig", "s3Uri").should eq("s3://#{key.sub("/input.jsonl", "/output")}")
        requests[1].resource.should eq("/model-invocation-job/#{URI.encode_www_form(arn)}")
      end
    end

    it "rejects tools, structured output, mixed models, and missing storage before uploading" do
      provider = bedrock
      request = ->(model : String, payload : String) do
        {"custom_id" => JSON::Any.new("0"), "model" => JSON::Any.new(model), "payload" => j(payload)}
      end
      expect_raises(CrystalLLM::Error, /do not support tools or structured output/) do
        provider.create_batch([request.call("amazon.nova-2-lite-v1:0", %({"messages": [], "toolConfig": {}}))])
      end
      expect_raises(CrystalLLM::Error, /one model per submission/) do
        provider.create_batch([request.call("a.b", %({"messages": []})), request.call("c.d", %({"messages": []}))])
      end
      bare = BedrockSpec.provider(BedrockSpec.config)
      expect_raises(CrystalLLM::ConfigurationError, /bedrock_batch_role_arn/) do
        bare.create_batch([request.call("a.b", %({"messages": []}))])
      end
      bare.config.bedrock_batch_role_arn = "role"
      expect_raises(CrystalLLM::ConfigurationError, /bedrock_batch_s3_uri/) do
        bare.create_batch([request.call("a.b", %({"messages": []}))])
      end
    end

    it "reads, stops, and collects a job, skipping the manifest and failing a record that failed" do
      s3 = BedrockSpec::S3.new
      output = "s3://crystal-llm-test/batches/out/job"
      s3.objects["crystal-llm-test/batches/out/job/input.jsonl.out"] = {
        [{recordId: "1", modelOutput: JSON.parse(CONVERSE_ANSWER)}.to_json,
         {recordId: "0", error: {message: "throttled"}}.to_json,
         {recordId: "2", errorMessage: "flat"}.to_json].join("\n"), "application/jsonl",
      }
      s3.objects["crystal-llm-test/batches/out/job/manifest.json.out"] = { %({"x": 1}), "application/json" }
      arn = "arn:aws:bedrock:us-east-1:123456789012:model-invocation-job/abc"
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        TransportSpec.json(context, 200, context.request.method == "POST" ? "{}" : job(arn, index == 2 ? "Stopping" : "Completed", "Converse", "amazon.nova-2-lite-v1:0", output))
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, requests|
        provider = bedrock(base)
        provider.cancel_batch(arn)["raw_status"].should eq("Stopping")
        found = provider.find_batch(arn)
        found["raw_status"].should eq("Completed")
        found["completed"].should eq(true)
        found["request_counts"]?.try(&.raw).should be_nil
        provider.batch_status("Completed", completed: true).should eq("succeeded")
        provider.batch_status("PartiallyCompleted", completed: true).should eq("succeeded")
        provider.batch_status("Stopped", completed: true).should eq("cancelled")
        provider.batch_status("Expired", completed: true).should eq("failed")
        provider.batch_status("InProgress", completed: false).should eq("pending")

        results = provider.batch_results(arn).sort_by(&.index)
        results.map(&.index).should eq([0, 1, 2])
        results[0].failure_status.should eq("failed")
        results[1].result.as(CrystalLLM::Message).content.should eq("Hi")
        results[1].result.as(CrystalLLM::Message).model.should eq("amazon.nova-2-lite-v1:0")
        results[2].failure_status.should eq("failed")
        requests.first.resource.should eq("/model-invocation-job/#{URI.encode_www_form(arn)}/stop")
      end
    end

    it "warns with the error message AWS gives" do
      s3 = BedrockSpec::S3.new
      s3.objects["crystal-llm-test/batches/out/input.jsonl.out"] = {
        {recordId: "3", error: {errorCode: 400, errorMessage: "bad input"}}.to_json, "application/jsonl",
      }
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, job("arn", "Completed", "Converse", "amazon.nova-2-lite-v1:0",
          "s3://crystal-llm-test/batches/out"))
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, _requests|
        log = capture_log { bedrock(base).batch_results("arn").map(&.failure_status).should eq(["failed"]) }

        log.should contain("Batch request 3 failed: bad input")
      end
    end

    it "raises while a job has no output, and returns nothing for a failed or stopped one" do
      arn = "arn:aws:bedrock:us-east-1:123456789012:model-invocation-job/abc"
      status = "InProgress"
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, job(arn, status, "Converse", "amazon.nova-2-lite-v1:0"))
        nil
      end
      BedrockSpec.with_server(handler) do |base, _requests|
        provider = bedrock(base)
        expect_raises(CrystalLLM::Error, /no S3 output URI yet/) { provider.batch_results(arn) }
        %w[Failed Stopped Expired].each do |ended|
          status = ended
          provider.batch_results(arn).should be_empty
        end
      end
    end
  end

  describe CrystalLLM::Providers::Bedrock::Anthropic::Batches do
    it "routes Anthropic payloads to InvokeModel jobs, writing the betas into each record" do
      s3 = BedrockSpec::S3.new
      model_id = "eu.anthropic.claude-sonnet-5-5"
      arn = "arn:aws:bedrock:eu-central-1:123:model-invocation-job/x"
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, context.request.method == "POST" ? %({"jobArn": "#{arn}"}) : job(arn, "Submitted", "InvokeModel", "arn:aws:bedrock:eu-central-1:123:inference-profile/#{model_id}"))
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, requests|
        provider = bedrock(base, region: "eu-central-1")
        payload = h(%({"anthropic_version": "bedrock-2023-05-31", "max_tokens": 10, "messages": [], "stream": false}))
        batch = provider.create_batch([{"custom_id" => JSON::Any.new("0"), "model" => JSON::Any.new(model_id),
                                        "payload" => JSON::Any.new(payload),
                                        "headers" => j(%({"anthropic-beta": "compact-2026-01-12"}))}])

        batch["batch_protocol"].should eq("anthropic")
        JSON.parse(s3.objects.values.first[0]).should eq(j(%({"recordId": "0", "modelInput": {"anthropic_version":
          "bedrock-2023-05-31", "max_tokens": 10, "messages": [], "anthropic_beta": ["compact-2026-01-12"]}})))
        JSON.parse(requests.first.body)["modelInvocationType"].should eq("InvokeModel")
      end
    end

    it "parses Anthropic message outputs under the model that was called" do
      s3 = BedrockSpec::S3.new
      model_id = "eu.anthropic.claude-sonnet-5-5"
      output = "s3://crystal-llm-test/batches/out"
      s3.objects["crystal-llm-test/batches/out/input.jsonl.out"] = {
        {recordId: "3", modelOutput: JSON.parse(ANTHROPIC_ANSWER)}.to_json, "application/jsonl",
      }
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, job("arn", "Completed", "InvokeModel", model_id, output))
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, _requests|
        provider = bedrock(base, region: "eu-central-1")
        provider.find_batch("arn")["batch_protocol"].should eq("anthropic")
        result = provider.batch_results("arn", batch_protocol: "anthropic").first

        result.index.should eq(3)
        message = result.result.as(CrystalLLM::Message)
        message.content.should eq("Hi")
        message.role.should eq("assistant")
        message.model.should eq(model_id)
      end
    end
  end

  describe CrystalLLM::Protocols::InvokeModel::EmbeddingBatches do
    request = ->(index : Int32, text : JSON::Any) do
      {"custom_id" => JSON::Any.new(index.to_s), "model" => JSON::Any.new("amazon.titan-embed-text-v2:0"),
       "text" => text, "payload" => j(%({"inputText": "placeholder", "dimensions": 256, "normalize": true}))}
    end

    it "stages Titan request bodies as InvokeModel records with scalar and array identity" do
      s3 = BedrockSpec::S3.new
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, context.request.method == "POST" ? %({"jobArn": "arn"}) : {jobArn: "arn", status: "Submitted", modelInvocationType: "InvokeModel", modelId: "amazon.titan-embed-text-v2:0",
                                                                                                    jobName: "crystal-llm-embed-2-0123456789abcdef"}.to_json)
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, requests|
        batch = bedrock(base).create_batch([request.call(0, JSON::Any.new("one")), request.call(1, j(%(["a", "b"])))])

        batch["batch_protocol"].should eq("titan_text_embeddings")
        batch["request_count"].should eq(2)
        records = s3.objects.values.first[0].lines.map { |line| JSON.parse(line) }
        records.map(&.["recordId"]).should eq(%w[cllm-0-0-1-s cllm-1-0-2-a cllm-1-1-2-a])
        records.map(&.dig("modelInput", "inputText")).should eq(%w[one a b])
        records.first["modelInput"].should eq(j(%({"inputText": "one", "dimensions": 256, "normalize": true})))
        JSON.parse(requests.first.body)["jobName"].as_s.should match(/\Acrystal-llm-embed-2-[0-9a-f]{16}\z/)
      end
    end

    it "collects shuffled shards into typed embeddings, failing an array with an error or a duplicate" do
      s3 = BedrockSpec::S3.new
      lines = [
        {recordId: "cllm-1-1-2-a", modelOutput: {embedding: [0.3], inputTextTokenCount: 2}},
        {recordId: "cllm-0-0-1-s", modelOutput: {embedding: [0.1], inputTextTokenCount: 1}},
        {recordId: "cllm-1-0-2-a", modelOutput: {embedding: [0.2], inputTextTokenCount: 3}},
        {recordId: "cllm-2-0-2-a", error: {message: "too long"}},
        {recordId: "cllm-2-1-2-a", modelOutput: {embedding: [0.5]}},
        {recordId: "cllm-3-0-2-a", modelOutput: {embedding: [0.5]}},
        {recordId: "cllm-3-0-2-a", modelOutput: {embedding: [0.6]}},
        {recordId: "cllm-4-0-2-a", modelOutput: {embedding: [0.7]}},
        {recordId: "cllm-5-0-1-s", modelOutput: {embedding: [] of Float64}},
      ]
      s3.objects["crystal-llm-test/batches/out/a.jsonl.out"] = {lines.map(&.to_json).join("\n"), "application/jsonl"}
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, job("arn", "Completed", "InvokeModel", "amazon.titan-embed-text-v2:0",
          "s3://crystal-llm-test/batches/out"))
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, _requests|
        results = bedrock(base).batch_results("arn", batch_protocol: "titan_text_embeddings").sort_by(&.index)

        results.map(&.index).should eq([0, 1, 2, 3, 5])
        results[0].result.as(CrystalLLM::Embedding).vectors.should eq([0.1])
        array = results[1].result.as(CrystalLLM::Embedding)
        array.vectors.should eq([[0.2], [0.3]])
        array.tokens.input.should eq(5)
        results[2].failure_status.should eq("failed")
        results[3].failure_status.should eq("failed")
        results[4].failure_status.should eq("failed")
      end
    end

    it "warns with the error message AWS gives" do
      s3 = BedrockSpec::S3.new
      s3.objects["crystal-llm-test/batches/out/a.jsonl.out"] = {
        {recordId: "cllm-0-0-1-s", error: {errorCode: 400, errorMessage: "bad input"}}.to_json, "application/jsonl",
      }
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        TransportSpec.json(context, 200, job("arn", "Completed", "InvokeModel", "amazon.titan-embed-text-v2:0",
          "s3://crystal-llm-test/batches/out"))
        nil
      end
      BedrockSpec.with_s3(s3, handler) do |base, _requests|
        log = capture_log do
          results = bedrock(base).batch_results("arn", batch_protocol: "titan_text_embeddings")
          results.map { |result| {result.index, result.failure_status} }.should eq([{0, "failed"}])
        end

        log.should contain("Batch request 0 failed: bad input")
      end
    end

    describe "through the public API" do
      arn = "arn:aws:bedrock:us-east-1:123456789012:model-invocation-job/fixture"
      model = "amazon.titan-embed-text-v2:0"
      # Serves an embedding job of three requests in *status* whose output
      # shard holds *records*, and yields a context, the shard's store and
      # the requests.
      serve = ->(status : String, records : Array(String), run : Proc(CrystalLLM::Context, BedrockSpec::S3, Array(TransportSpec::Request), Nil)) do
        s3 = BedrockSpec::S3.new
        s3.objects["crystal-llm-test/batches/test/output/shard.jsonl.out"] = {records.join("\n"), "application/jsonl"}
        handler = ->(context : HTTP::Server::Context, _index : Int32) do
          TransportSpec.json(context, 200, context.request.method == "POST" ? {jobArn: arn}.to_json : {
            jobArn: arn, status: status, modelId: model, modelInvocationType: "InvokeModel",
            jobName: "crystal-llm-embed-3-0123456789abcdef",
            outputDataConfig: {s3OutputDataConfig: {s3Uri: "s3://crystal-llm-test/batches/test/output"}},
          }.to_json)
          nil
        end
        BedrockSpec.register
        BedrockSpec.with_s3(s3, handler) do |base, requests|
          run.call(CrystalLLM::Context.new(bedrock(base).config), s3, requests)
        end
        nil
      end
      none = [] of String
      output = ->(id : String, vector : String) do
        %({"recordId": "#{id}", "modelOutput": {"embedding": #{vector}, "inputTextTokenCount": 2}})
      end
      stage = ->(context : CrystalLLM::Context) do
        ["Ruby", ["Rails"], ["Python", "JavaScript"]].map do |text|
          context.embed_later(text, model: model, provider: :bedrock, dimensions: 256)
        end
      end

      it "restores the parser and the slot count when a batch is found by id" do
        records = [output.call("cllm-0-0-1-s", "[0.1, 0.2]"), output.call("cllm-1-0-1-a", "[0.3, 0.4]")]
        serve.call("Completed", records, ->(context : CrystalLLM::Context, _s3 : BedrockSpec::S3, _requests : Array(TransportSpec::Request)) do
          batch = CrystalLLM::Batch.find(arn, provider: :bedrock, context: context)
          results = batch.results

          batch.batch_protocol.should eq("titan_text_embeddings")
          results.size.should eq(3)
          results[0].as(CrystalLLM::Embedding).vectors.should eq([0.1, 0.2])
          results[1].as(CrystalLLM::Embedding).vectors.should eq([[0.3, 0.4]])
          results[2].should be_nil
          batch.statuses.should eq(%w[succeeded succeeded failed])
          results[0].as(CrystalLLM::Embedding).model.should eq(model)
          nil
        end)
      end

      it "fills the staged requests and their usage once, however often the results are read" do
        records = [output.call("cllm-0-0-1-s", "[0.1]"), output.call("cllm-1-0-1-a", "[0.2]"),
                   output.call("cllm-2-1-2-a", "[0.4]"), output.call("cllm-2-0-2-a", "[0.3]")]
        serve.call("Completed", records, ->(context : CrystalLLM::Context, s3 : BedrockSpec::S3, requests : Array(TransportSpec::Request)) do
          staged = stage.call(context)
          batch = CrystalLLM.batch(staged)
          original = batch.results
          batch.results

          staged.map(&.result).should eq(original)
          original.map(&.as(CrystalLLM::Embedding).vectors).should eq([[0.1], [[0.2]], [[0.3], [0.4]]])
          original.map(&.as(CrystalLLM::Embedding).crystal_llm_usage_entries.size).should eq([1, 1, 1])
          input = s3.objects.find! { |key, _| key.ends_with?("input.jsonl") }.last[0].lines.map { |line| JSON.parse(line) }
          input.map(&.["recordId"]).should eq(%w[cllm-0-0-1-s cllm-1-0-1-a cllm-2-0-2-a cllm-2-1-2-a])
          JSON.parse(requests.first.body)["modelInvocationType"].should eq("InvokeModel")
          nil
        end)
      end

      it "keeps the parser and the slot count of a cancelled batch" do
        serve.call("Stopped", none, ->(context : CrystalLLM::Context, _s3 : BedrockSpec::S3, requests : Array(TransportSpec::Request)) do
          cancelled = CrystalLLM::Providers::Bedrock.new(context.config).cancel_batch(arn)

          cancelled["raw_status"].should eq("Stopped")
          cancelled["request_count"].should eq(3)
          cancelled["completed"].should eq(true)
          cancelled["batch_protocol"].should eq("titan_text_embeddings")
          requests.first.resource.should end_with("/stop")
          nil
        end)
      end

      it "fails malformed records and raises for an unknown record ID" do
        records = [output.call("cllm-0-0-2-s", "[0.1]"), output.call("cllm-0-1-2-s", "[0.2]"),
                   output.call("cllm-1-0-1-s", %(["invalid"])), output.call("cllm-2-0-1-a", "[null]"),
                   output.call("cllm-3-1-1-s", "[0.1]")]
        serve.call("Completed", records, ->(context : CrystalLLM::Context, s3 : BedrockSpec::S3, _requests : Array(TransportSpec::Request)) do
          provider = CrystalLLM::Providers::Bedrock.new(context.config)
          provider.batch_results(arn, batch_protocol: "titan_text_embeddings")
            .map { |result| {result.index, result.failure_status} }
            .should eq([{0, "failed"}, {1, "failed"}, {2, "failed"}, {3, "failed"}])

          s3.objects["crystal-llm-test/batches/test/output/shard.jsonl.out"] = {output.call("unknown-id", "[0.1]"), "application/jsonl"}
          expect_raises(CrystalLLM::Error, /record ID/) do
            provider.batch_results(arn, batch_protocol: "titan_text_embeddings")
          end
          nil
        end)
      end

      it "uses the Titan multimodal text request envelope" do
        serve.call("Submitted", none, ->(context : CrystalLLM::Context, _s3 : BedrockSpec::S3, _requests : Array(TransportSpec::Request)) do
          staged = context.embed_later("Ruby", model: "amazon.titan-embed-image-v1", provider: :bedrock, dimensions: 256)

          staged.render.should eq(h(%({"inputText": "Ruby", "embeddingConfig": {"outputEmbeddingLength": 256}})))
          CrystalLLM::Providers::Bedrock.new(context.config).embedding_batch_protocol("amazon.titan-embed-image-v1")
            .should_not be_nil
          nil
        end)
      end
    end

    it "requires a role and a bucket prefix before uploading anything" do
      config = BedrockSpec.config
      config.bedrock_batch_s3_uri = "s3://crystal-llm-test/batches"
      expect_raises(CrystalLLM::ConfigurationError, /role_arn/) do
        BedrockSpec.provider(config).create_batch([request.call(0, JSON::Any.new("x"))])
      end
      config = BedrockSpec.config
      config.bedrock_batch_role_arn = "arn:aws:iam::123456789012:role/BedrockBatch"
      expect_raises(CrystalLLM::ConfigurationError, /s3_uri/) do
        BedrockSpec.provider(config).create_batch([request.call(0, JSON::Any.new("x"))])
      end
    end

    it "requires valid Titan inputs and one supported model before uploading anything" do
      provider = bedrock
      expect_raises(ArgumentError, /nonempty list of text strings/) { provider.create_batch([request.call(0, j("[]"))]) }
      other = request.call(0, JSON::Any.new("x")).merge({"model" => JSON::Any.new("cohere.embed-v4:0")})
      expect_raises(CrystalLLM::Error, /one supported Titan embedding model/) { provider.create_batch([other]) }
      not_titan = request.call(0, JSON::Any.new("x")).merge({"payload" => j(%({"texts": ["x"]}))})
      expect_raises(ArgumentError, /require Titan embedding requests/) { provider.create_batch([not_titan]) }
    end
  end
end

describe CrystalLLM::Protocols::Bedrock::Guardrails do
  blocked = %({"action": "GUARDRAIL_INTERVENED", "assessments": [{"topicPolicy": {"topics": [{"name": "Restricted topic",
    "action": "BLOCKED"}]}, "sensitiveInformationPolicy": {"piiEntities": [{"type": "EMAIL", "action": "ANONYMIZED"}],
    "regexes": [{"name": "Account number", "action": "BLOCKED"}, {"name": "Ignored", "action": "NONE"}]},
    "contentPolicy": {"filters": [{"type": "VIOLENCE", "confidence": "HIGH", "action": "BLOCKED"}]}}]})

  it "signs a model-free request and keeps the policy assessment without invented scores or usage" do
    BedrockSpec.with_server(BedrockSpec.json_handler(blocked, headers: {"x-amzn-requestid" => "request-1"})) do |base, requests|
      result = bedrock(base, region: "us-west-2").moderate("Review this.", model: nil)

      JSON.parse(requests.first.body).should eq(j(%({"source": "INPUT", "content": [{"text": {"text": "Review this."}}]})))
      requests.first.resource.should eq("/guardrail/test-guardrail/version/1/apply")
      requests.first.headers["Authorization"].should contain("/us-west-2/bedrock/aws4_request")
      result.id.should eq("request-1")
      result.model.should eq("test-guardrail:1")
      result.flagged?.should be_true
      result.results.first.categories.sort.should eq(["Account number", "EMAIL", "Restricted topic", "VIOLENCE"])
      result.results.first.category_scores.should be_empty
      result.raw.should eq(JSON.parse(blocked))
      result.crystal_llm_usage_entries.map(&.model).should eq(["test-guardrail:1"])
      result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])
    end
  end

  it "returns one verdict per input and serializes images with output options" do
    replies = [%({"action": "NONE"}), %({"action": "GUARDRAIL_INTERVENED"})]
    handler = ->(context : HTTP::Server::Context, index : Int32) do
      TransportSpec.json(context, 200, replies[(index - 1) % 2])
      nil
    end
    BedrockSpec.with_server(handler) do |base, requests|
      provider = bedrock(base)
      result = provider.moderate(["First", "Second"], model: nil)
      result.results.map(&.flagged?).should eq([false, true])
      result.raw.should eq(j(%([{"action": "NONE"}, {"action": "GUARDRAIL_INTERVENED"}])))
      result.id.should be_nil
      result.crystal_llm_usage_entries.map(&.status).should eq(%w[succeeded succeeded])

      png = CrystalLLM::Attachment.new(IO::Memory.new(File.read(File.expand_path("../fixtures/ruby.png", __DIR__))),
        filename: "ruby.png")
      provider.moderate("Look", model: nil, with: png, provider_options: h(%({"source": "OUTPUT", "outputScope": "FULL"})))
      body = JSON.parse(requests.last.body)
      body["source"].should eq("OUTPUT")
      body["outputScope"].should eq("FULL")
      body["content"][1].should eq(j({image: {format: "png", source: {bytes: png.encoded}}}.to_json))
    end
  end

  it "rejects a model, bad input, other attachments, unknown options, and an unrecognized verdict" do
    provider = bedrock
    expect_raises(ArgumentError, /do not accept a model/) { provider.moderate("x", model: BedrockSpec.model("x.y")) }
    expect_raises(ArgumentError, /nonempty array of texts/) { provider.moderate([] of String, model: nil) }
    expect_raises(ArgumentError, /requires text or an image/) { provider.moderate(nil, model: nil) }
    png = CrystalLLM::Attachment.new(IO::Memory.new("x"), filename: "ruby.png")
    expect_raises(ArgumentError, /one text input at a time/) { provider.moderate(["a", "b"], model: nil, with: png) }
    text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
    expect_raises(CrystalLLM::UnsupportedAttachmentError) { provider.moderate("x", model: nil, with: text) }
    expect_raises(ArgumentError, /only support source and outputScope: other/) do
      provider.moderate("x", model: nil, provider_options: h(%({"other": 1})))
    end
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"action": "MAYBE"}))) do |base, _requests|
      expect_raises(CrystalLLM::Error, /no recognized verdict/) { bedrock(base).moderate("x", model: nil) }
    end
  end
end

describe CrystalLLM::Protocols::Bedrock::Rerank do
  documents = ["Python is a language.", "Ruby is a programming language."]

  it "signs the agent-runtime request for its model ARN, and reads every result page" do
    pages = [%({"results": [{"index": 1, "relevanceScore": 0.91}], "nextToken": "page2"}),
             %({"results": [{"index": 0, "relevanceScore": 0.12}]})]
    handler = ->(context : HTTP::Server::Context, index : Int32) do
      TransportSpec.json(context, 200, pages[index - 1])
      nil
    end
    BedrockSpec.with_server(handler) do |base, requests|
      result = bedrock(base, region: "us-west-2").rerank("Ruby language", documents,
        model: BedrockSpec.model("amazon.rerank-v1:0"), top_n: 1)

      payload = JSON.parse(requests.first.body)
      payload["queries"].should eq(j(%([{"type": "TEXT", "textQuery": {"text": "Ruby language"}}])))
      payload.dig("rerankingConfiguration", "bedrockRerankingConfiguration").should eq(j(%({"modelConfiguration":
        {"modelArn": "arn:aws:bedrock:us-west-2::foundation-model/amazon.rerank-v1:0"}, "numberOfResults": 1})))
      payload["sources"].as_a.last.dig("inlineDocumentSource", "textDocument", "text").should eq(documents.last)
      requests.first.resource.should eq("/rerank")
      requests.first.headers["Authorization"].should contain("/us-west-2/bedrock/aws4_request")
      JSON.parse(requests.last.body)["nextToken"].should eq("page2")
      result.results.map(&.index).should eq([1, 0])
      result.results.map(&.document).should eq(documents.reverse)
      result.results.first.score.should eq(0.91)
      result.raw.should eq(JSON.parse("[#{pages.join(",")}]"))
      result.crystal_llm_usage_entries.map(&.status).should eq(%w[succeeded succeeded])
    end
  end

  it "keeps a successful page succeeded when a later request fails, without inventing usage" do
    pages = [%({"results": [{"index": 1, "relevanceScore": 0.9}], "nextToken": "page2"})]
    handler = ->(context : HTTP::Server::Context, index : Int32) do
      if page = pages[index - 1]?
        TransportSpec.json(context, 200, page)
      else
        drop(context)
      end
      nil
    end
    BedrockSpec.with_server(handler) do |base, requests|
      recorder = FakeOps::Recorder.new
      provider = bedrock(base)
      provider.config.instrumenter = recorder

      expect_raises(CrystalLLM::ConnectionError) do
        provider.rerank("Ruby language", documents, model: BedrockSpec.model("amazon.rerank-v1:0"))
      end

      requests.size.should eq(2)
      attempts = FakeOps.usage(recorder)
      attempts.map(&.["status"]).should eq(%w[succeeded failed])
      attempts.map(&.["tokens"].as(CrystalLLM::Tokens).to_h).should eq([{} of String => JSON::Any, {} of String => JSON::Any])
      attempts.map(&.["cost"].as(CrystalLLM::Cost).total).should eq([nil, nil])
    end
  end

  it "sends JSON documents as such, beside text, and returns them" do
    reply = %({"results": [{"index": 0, "relevanceScore": 0.9}, {"index": 1, "relevanceScore": 0.1}]})
    BedrockSpec.with_server(BedrockSpec.json_handler(reply)) do |base, requests|
      document = h(%({"title": "Ruby", "body": "A programming language"}))
      mixed = [document, "Python"] of CrystalLLM::Rerank::Document
      result = bedrock(base).rerank("Ruby", mixed, model: BedrockSpec.model("amazon.rerank-v1:0"))

      JSON.parse(requests.first.body)["sources"].should eq(j(%([
        {"type": "INLINE", "inlineDocumentSource": {"type": "JSON",
          "jsonDocument": {"title": "Ruby", "body": "A programming language"}}},
        {"type": "INLINE", "inlineDocumentSource": {"type": "TEXT", "textDocument": {"text": "Python"}}}])))
      result.results.map(&.document).should eq([document, "Python"])
      result.results.map(&.text).should eq([nil, "Python"])
    end
  end

  it "merges model-specific parameters beside the model ARN" do
    fields = h(%({"rerankingConfiguration": {"bedrockRerankingConfiguration": {"modelConfiguration":
      {"additionalModelRequestFields": {"max_tokens_per_doc": 128}}}}}))
    payload = CrystalLLM::Protocols::Bedrock::Rerank.new(bedrock, BedrockSpec.model("amazon.rerank-v1:0"))
      .render_rerank_payload("Ruby", ["Ruby"], model: "amazon.rerank-v1:0", provider_options: fields)

    payload["rerankingConfiguration"].dig("bedrockRerankingConfiguration", "modelConfiguration").should eq(j(%({
      "modelArn": "arn:aws:bedrock:us-east-1::foundation-model/amazon.rerank-v1:0",
      "additionalModelRequestFields": {"max_tokens_per_doc": 128}})))
  end

  it "leaves document counts, top_n, and model support to Bedrock" do
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"results": []}))) do |base, requests|
      bedrock(base).rerank("", Array.new(1001, "text"), model: BedrockSpec.model("amazon.nova-2-lite-v1:0"), top_n: 0)

      requests.size.should eq(1)
      payload = JSON.parse(requests.first.body)
      payload["sources"].as_a.size.should eq(1001)
      configuration = payload.dig("rerankingConfiguration", "bedrockRerankingConfiguration")
      configuration["numberOfResults"].should eq(0)
      configuration.dig("modelConfiguration", "modelArn").as_s.should end_with("foundation-model/amazon.nova-2-lite-v1:0")
    end
  end

  it "rejects an index repeated across pages, which would pair a score with the wrong document" do
    pages = [%({"results": [{"index": 0, "relevanceScore": 0.9}], "nextToken": "next"}),
             %({"results": [{"index": 0, "relevanceScore": 0.8}]})]
    handler = ->(context : HTTP::Server::Context, index : Int32) { TransportSpec.json(context, 200, pages[index - 1]); nil }
    BedrockSpec.with_server(handler) do |base, requests|
      expect_raises(CrystalLLM::Error, "Bedrock reranking returned a duplicate document index") do
        bedrock(base).rerank("Ruby", documents, model: BedrockSpec.model("amazon.rerank-v1:0"))
      end
      requests.size.should eq(2)
    end
  end

  it "rejects invalid or duplicate indices and a repeated pagination token" do
    { %({"results": [{"index": 5, "relevanceScore": 0.1}]})                                      => /invalid document index/,
     %({"results": [{"index": 0, "relevanceScore": 0.1}, {"index": 0, "relevanceScore": 0.2}]}) => /duplicate document index/,
     %({"results": [], "nextToken": "same"})                                                    => /repeated pagination token/ }.each do |body, message|
      BedrockSpec.with_server(BedrockSpec.json_handler(body)) do |base, _requests|
        expect_raises(CrystalLLM::Error, message) do
          bedrock(base).rerank("q", documents, model: BedrockSpec.model("amazon.rerank-v1:0"))
        end
      end
    end
  end
end

describe CrystalLLM::Protocols::Bedrock::AsyncVideos do
  arn = "arn:aws:bedrock:us-east-1:123456789012:async-invoke/abc123"
  png = -> { CrystalLLM::Attachment.new(IO::Memory.new(File.read(File.expand_path("../fixtures/ruby.png", __DIR__))), filename: "ruby.png") }

  it "signs one submission, polls its ARN, and downloads the single MP4 under the output prefix" do
    s3 = BedrockSpec::S3.new
    s3.objects["crystal-llm-test/videos/out/abc123/output.mp4"] = {"MP4BYTES", "video/mp4"}
    s3.objects["crystal-llm-test/videos/out/abc123/manifest.json"] = {"{}", "application/json"}
    handler = ->(context : HTTP::Server::Context, _index : Int32) do
      body = if context.request.method == "POST"
               %({"invocationArn": "#{arn}"})
             else
               {status: "Completed", outputDataConfig: {s3OutputDataConfig: {s3Uri: "s3://crystal-llm-test/videos/out/abc123//"}}}.to_json
             end
      TransportSpec.json(context, 200, body)
      nil
    end
    BedrockSpec.with_s3(s3, handler) do |base, requests|
      provider = bedrock(base)
      job = provider.animate_later("A boat", model: BedrockSpec.model("luma.ray-v2:0"), with: [png.call, png.call],
        provider_options: h(%({"duration": "5s", "resolution": "720p", "tags": [{"key": "k", "value": "v"}]})))

      job.id.should eq(arn)
      job.duration.should eq(5)
      job.resolution.should eq("720p")
      submission = JSON.parse(requests.first.body)
      submission["modelId"].should eq("luma.ray-v2:0")
      submission.dig("modelInput", "prompt").should eq("A boat")
      submission.dig("modelInput", "keyframes", "frame1", "source", "media_type").should eq("image/png")
      submission.dig("modelInput", "duration").should eq("5s")
      submission["tags"].should eq(j(%([{"key": "k", "value": "v"}])))
      submission.dig("outputDataConfig", "s3OutputDataConfig", "s3Uri").should eq("s3://crystal-llm-test/videos/out")
      submission["clientRequestToken"].as_s.size.should eq(36)

      job.refresh.completed?.should be_true
      requests.last.resource.should eq("/async-invoke/#{URI.encode_www_form(arn)}")
      video = job.video.not_nil!
      video.to_blob.should eq("MP4BYTES".to_slice)
      video.mime_type.should eq("video/mp4")
    end
  end

  it "finds a job through the protocol its model selects" do
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"status": "InProgress"}))) do |base, requests|
      BedrockSpec.register
      context = CrystalLLM.context do |config|
        config.bedrock_region = "us-east-1"
        config.bedrock_api_key = "key"
        config.bedrock_secret_key = "secret"
        config.bedrock_api_base = base
      end
      job = CrystalLLM::VideoJob.find(arn, model: "luma.ray-v2:0", provider: :bedrock, context: context)

      {job.id, job.model, job.status}.should eq({arn, "luma.ray-v2:0", "pending"})
      requests.map(&.resource).should eq(["/async-invoke/#{URI.encode_www_form(arn)}"])
    end
  end

  it "renders first and last frames in the model input and keeps request options outside it" do
    first = CrystalLLM::Attachment.new(IO::Memory.new("first-frame"), filename: "first.png")
    last = CrystalLLM::Attachment.new(IO::Memory.new("last-frame"), filename: "last.jpg")
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"invocationArn": "#{arn}"}))) do |base, requests|
      job = bedrock(base).animate_later("A boat turns", model: BedrockSpec.model("luma.ray-v2:0"), with: [first, last],
        provider_options: h(%({"aspect_ratio": "16:9", "clientRequestToken": "request-123",
          "tags": [{"key": "test", "value": "video"}]})))

      {job.id, job.status, job.model}.should eq({arn, "pending", "luma.ray-v2:0"})
      payload = JSON.parse(requests.first.body)
      payload["clientRequestToken"].should eq("request-123")
      payload["tags"].should eq(j(%([{"key": "test", "value": "video"}])))
      payload["modelInput"].should eq(j(%({"prompt": "A boat turns", "aspect_ratio": "16:9", "keyframes": {
        "frame0": {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                   "data": "#{Base64.strict_encode("first-frame")}"}},
        "frame1": {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg",
                   "data": "#{Base64.strict_encode("last-frame")}"}}}})))
    end
  end

  {
    "s3://test-bucket/videos"              => "s3://test-bucket/videos/",
    "s3://test-bucket/videos/"             => "s3://test-bucket/videos/",
    "s3://test-bucket/videos///"           => "s3://test-bucket/videos/",
    "s3://test-bucket/nested//videos///"   => "s3://test-bucket/nested//videos/",
    "s3://test-bucket/vidéos///"           => "s3://test-bucket/vidéos/",
    "s3://test-bucket/#{"/" * 2_000}video" => "s3://test-bucket/#{"/" * 2_000}video/",
  }.each do |prefix, expected|
    it "normalizes trailing slashes in #{prefix.size > 100 ? "a prefix with a long run of internal slashes" : prefix}" do
      s3 = BedrockSpec::S3.new
      s3.objects["#{expected.lchop("s3://")}video.mp4"] = {"video bytes", "video/mp4"}
      BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
        raw = j({outputDataConfig: {s3OutputDataConfig: {s3Uri: prefix}}}.to_json)
        job = CrystalLLM::VideoJob.new(id: arn, model: "luma.ray-v2:0", status: "completed", raw: raw,
          protocol: CrystalLLM::Protocols::Bedrock::AsyncVideos.new(bedrock, BedrockSpec.model("luma.ray-v2:0")))

        job.video.not_nil!.to_blob.should eq("video bytes".to_slice)
        URI.parse(s3.requests.first.resource).query_params["prefix"].should eq(expected.lchop("s3://test-bucket/"))
        s3.requests.map(&.method).should eq(%w[GET GET])
        job.raw.should eq(raw)
      end
    end
  end

  it "does not repeat an uncertain submission despite configured retries" do
    handler = ->(context : HTTP::Server::Context, _index : Int32) { drop(context); nil }
    BedrockSpec.with_server(handler) do |base, requests|
      provider = bedrock(base)
      provider.config.max_retries = 3

      expect_raises(CrystalLLM::ConnectionError) do
        provider.animate_later("A boat", model: BedrockSpec.model("luma.ray-v2:0"))
      end
      requests.size.should eq(1)
    end
  end

  it "takes no other prefix for its output, the batch destination included" do
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"invocationArn": "#{arn}"}))) do |base, requests|
      provider = bedrock(base)
      [nil, "s3://bucket", "https://bucket.test/videos", "s3://bucket/"].each do |uri|
        provider.config.bedrock_video_s3_uri = uri
        expect_raises(CrystalLLM::ConfigurationError, /bedrock_video_s3_uri/) do
          provider.animate_later("A boat", model: BedrockSpec.model("luma.ray-v2:0"))
        end
      end
      requests.should be_empty
    end
  end

  it "leaves prompt length and keyframe image formats to Bedrock" do
    webp = CrystalLLM::Attachment.new(IO::Memory.new("frame"), filename: "frame.webp")
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"invocationArn": "#{arn}"}))) do |base, requests|
      bedrock(base).animate_later("x" * 5001, model: BedrockSpec.model("luma.ray-v2:0"), with: webp)

      input = JSON.parse(requests.first.body)["modelInput"]
      input["prompt"].as_s.size.should eq(5001)
      input.dig("keyframes", "frame0", "source", "media_type").should eq("image/webp")
    end
  end

  it "keeps failed job metadata and rejects unknown job states and a response without an ARN" do
    replies = [%({"status": "Failed", "failureMessage": "The model rejected the prompt"}), %({"status": "Weird"}), %({})]
    handler = ->(context : HTTP::Server::Context, index : Int32) do
      TransportSpec.json(context, 200, replies[index - 1])
      nil
    end
    BedrockSpec.with_server(handler) do |base, _requests|
      provider = bedrock(base)
      protocol = CrystalLLM::Protocols::Bedrock::AsyncVideos.new(provider, BedrockSpec.model("luma.ray-v2:0"))
      job = CrystalLLM::VideoJob.new(id: arn, protocol: protocol, model: "luma.ray-v2:0").refresh
      job.failed?.should be_true
      job.raw.not_nil!["failureMessage"].should eq("The model rejected the prompt")
      expect_raises(CrystalLLM::Error, /The model rejected the prompt/) { job.video }
      expect_raises(CrystalLLM::Error, /Unknown Bedrock video status: "Weird"/) do
        CrystalLLM::VideoJob.new(id: arn, protocol: protocol, model: "luma.ray-v2:0").refresh
      end
      expect_raises(CrystalLLM::Error, /invocation ARN/) do
        provider.animate_later("A boat", model: BedrockSpec.model("luma.ray-v2:0"))
      end
    end
  end

  it "requires an explicit output prefix, and rejects unsupported models, attachments, and extensions" do
    config = BedrockSpec.config
    provider = BedrockSpec.provider(config)
    model = BedrockSpec.model("luma.ray-v2:0")
    expect_raises(CrystalLLM::ConfigurationError, /bedrock_video_s3_uri/) { provider.animate_later("x", model: model) }
    expect_raises(CrystalLLM::Error, /video generation is not supported/) do
      provider.animate_later("x", model: BedrockSpec.model("amazon.nova-reel-v1:0"))
    end
    expect_raises(ArgumentError, /at most two reference images/) do
      bedrock.animate_later("x", model: model, with: [png.call, png.call, png.call])
    end
    text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
    expect_raises(CrystalLLM::UnsupportedAttachmentError) { bedrock.animate_later("x", model: model, with: text) }
    upload = CrystalLLM::UploadedFile.new(id: "s3://bucket/a.png", provider: "bedrock", mime_type: "image/png",
      filename: "a.png", uri: "s3://bucket/a.png")
    expect_raises(ArgumentError, /not uploaded file ids/) { bedrock.animate_later("x", model: model, with: upload) }
    expect_raises(CrystalLLM::Error, /doesn't support video extension/) do
      bedrock.animate_later("x", model: model, extend: CrystalLLM::Video.new(data: "x", mime_type: "video/mp4"))
    end
  end

  it "refuses to guess an output object when metadata or the single MP4 is absent" do
    s3 = BedrockSpec::S3.new
    s3.objects["crystal-llm-test/videos/out/a.mp4"] = {"1", "video/mp4"}
    s3.objects["crystal-llm-test/videos/out/b.MP4"] = {"2", "video/mp4"}
    BedrockSpec.with_s3(s3, BedrockSpec.json_handler("{}")) do |_base, _requests|
      protocol = CrystalLLM::Protocols::Bedrock::AsyncVideos.new(bedrock, BedrockSpec.model("luma.ray-v2:0"))
      missing = CrystalLLM::VideoJob.new(id: arn, protocol: protocol, model: "luma.ray-v2:0", status: "completed", raw: {} of String => JSON::Any)
      expect_raises(CrystalLLM::Error, /no output S3 URI/) { missing.video }
      two = CrystalLLM::VideoJob.new(id: arn, protocol: protocol, model: "luma.ray-v2:0", status: "completed",
        raw: j(%({"outputDataConfig": {"s3OutputDataConfig": {"s3Uri": "s3://crystal-llm-test/videos/out"}}})))
      2.times { expect_raises(CrystalLLM::Error, /exactly one MP4/) { two.video } }
      s3.objects.clear
      expect_raises(CrystalLLM::Error, /exactly one MP4/) { two.video }
      s3.requests.size.should eq(3)
    end
  end
end
