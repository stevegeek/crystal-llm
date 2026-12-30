# ported from spec/ruby_llm/providers/bedrock_spec.rb, providers/bedrock/connection_spec.rb,
# providers/bedrock/capabilities_spec.rb, and providers/bedrock/models_spec.rb @ ruby_llm 2.3.0
#
# Signatures are checked against values an independent SigV4 implementation
# computed (it reproduces the signing key of the AWS documentation's example),
# and against `BedrockSpec.expected_signature` for requests a local server
# received.
require "../spec_helper"
require "../support/bedrock_provider"

private alias Bedrock = CrystalLLM::Providers::Bedrock

private def bedrock_config(region : String? = "us-east-1", api_key : String? = nil, secret_key : String? = nil,
                           session_token : String? = nil,
                           credential_provider : Bedrock::CredentialProvider? = nil) : CrystalLLM::Configuration
  config = BedrockSpec.config(region: region, api_key: api_key, secret_key: secret_key, session_token: session_token)
  config.bedrock_credential_provider = credential_provider
  config
end

private def static_provider : Bedrock
  Bedrock.new(bedrock_config(api_key: "static-key", secret_key: "static-secret"))
end

private def model(id : String) : CrystalLLM::Model
  BedrockSpec.model(id)
end

private def embed_protocol(provider : Bedrock, id : String) : CrystalLLM::Protocol.class
  provider.protocol_for(model(id), CrystalLLM::Provider::Request.new(operation: "embed"))
end

private def chat_protocol(provider : Bedrock, id : String) : CrystalLLM::Protocol.class
  provider.protocol_for(CrystalLLM::Model.default(id, "bedrock"), CrystalLLM::Provider::Request.new)
end

private def response_of(body : String) : CrystalLLM::Transport::Response
  CrystalLLM::Transport::Response.new(status: 200, body: JSON.parse(body))
end

describe CrystalLLM::Providers::Bedrock do
  describe "registration" do
    it "registers its protocols, Converse first" do
      Bedrock.protocols.keys.should eq(%w[converse anthropic mantle_anthropic mantle_responses mantle_chat_completions
        voxtral_transcription titan_text_embeddings titan_multimodal_embeddings cohere_embeddings nova_embeddings
        stability_images rerank guardrails async_videos files])
      Bedrock.default_protocol.should eq("converse")
      Bedrock.protocols["converse"].batches?.should be_true
      Bedrock.protocols["anthropic"].batches?.should be_true
      Bedrock.protocols["titan_text_embeddings"].batches?.should be_true
      Bedrock.protocols["cohere_embeddings"].batches?.should be_false
    end

    it "declares its configuration" do
      Bedrock.configuration_options.should contain("bedrock_credential_provider")
      CrystalLLM::Configuration.options.should contain("bedrock_credential_provider")
      Bedrock.configuration_requirements.should eq(%w[bedrock_region])
      Bedrock.models_dev_provider_ids.should eq(%w[amazon-bedrock])
      Bedrock.open_telemetry_name.should eq("aws.bedrock")
      Bedrock.capabilities.should eq(Bedrock::Capabilities)
      Bedrock.model_required?(operation: "moderate").should be_false
      Bedrock.model_required?(operation: "embed").should be_true
    end
  end

  describe ".cache_write_input_multiplier" do
    it "prices one-hour Claude cache writes at twice the input price" do
      Bedrock.cache_write_input_multiplier("us.anthropic.claude-haiku-4-5-20251001-v1:0", "1h").should eq(2)
      Bedrock.cache_write_input_multiplier("anthropic.claude-haiku-4-5", "5m").should be_nil
    end

    it "leaves other model families at the registry cache-write price" do
      Bedrock.cache_write_input_multiplier("amazon.nova-2-lite-v1:0", "1h").should be_nil
    end
  end

  describe ".between_tools_off? and .thinking_off_control" do
    it "turns regional and mantle Sonnet 5.5 thinking off between tools" do
      Bedrock.between_tools_off?("eu.anthropic.claude-sonnet-5-5").should be_true
      Bedrock.between_tools_off?("anthropic.claude-sonnet-5-5").should be_true
      Bedrock.between_tools_off?("eu.anthropic.claude-haiku-4-5-20251001-v1:0").should be_false
      Bedrock.thinking_off_control("eu.anthropic.claude-sonnet-5-5").should eq({"enabled" => JSON::Any.new(false)})
      Bedrock.thinking_off_control("amazon.nova-2-lite-v1:0").should be_nil
    end
  end

  describe ".configured?" do
    it "accepts static credentials with a region" do
      Bedrock.configured?(bedrock_config(api_key: "static-key", secret_key: "static-secret")).should be_true
    end

    it "accepts a credential provider with a region" do
      Bedrock.configured?(bedrock_config(credential_provider: BedrockSpec::Credentials.new(BedrockSpec.credentials)))
        .should be_true
    end

    it "rejects a region without credentials" do
      Bedrock.configured?(bedrock_config).should be_false
    end

    it "rejects credentials without a region" do
      config = bedrock_config(region: nil, credential_provider: BedrockSpec::Credentials.new(BedrockSpec.credentials))
      Bedrock.configured?(config).should be_false
    end
  end

  describe "#initialize" do
    it "explains the alternative credential shapes" do
      expect_raises(CrystalLLM::ConfigurationError, /bedrock_credential_provider or bedrock_api_key/) do
        Bedrock.new(bedrock_config)
      end
    end

    it "names the region it misses" do
      expect_raises(CrystalLLM::ConfigurationError, /Missing configuration for Bedrock: bedrock_region/) do
        Bedrock.new(bedrock_config(region: nil, api_key: "key", secret_key: "secret"))
      end
    end
  end

  describe "#parse_error" do
    it "falls back to the generic parser for list-shaped errors" do
      static_provider.parse_error(response_of(%([{"message": "first"}, "second"]))).should eq("first. second")
    end

    it "reads the message, its capitalized spelling, a nested mantle error, and the error type" do
      provider = static_provider
      provider.parse_error(response_of(%({"message": "denied"}))).should eq("denied")
      provider.parse_error(response_of(%({"Message": "Denied"}))).should eq("Denied")
      provider.parse_error(response_of(%({"error": {"message": "nested", "code": "x"}}))).should eq("nested")
      provider.parse_error(response_of(%({"__type": "ValidationException"}))).should eq("ValidationException")
    end
  end

  describe "#parse_error_code" do
    it "reads the AWS error type from the header or the body" do
      headers = HTTP::Headers{"x-amzn-errortype" => "ThrottlingException:http://internal.amazon.com/coral/"}
      response = CrystalLLM::Transport::Response.new(status: 429, body: JSON.parse("{}"), headers: headers)
      static_provider.parse_error_code(response).should eq("ThrottlingException")

      body = response_of(%({"__type": "com.amazon.coral.validate#ValidationException", "message": "bad"}))
      static_provider.parse_error_code(body).should eq("ValidationException")
    end
  end

  describe "#sign_headers" do
    it "signs with static credentials" do
      provider = Bedrock.new(bedrock_config(api_key: "static-key", secret_key: "static-secret",
        session_token: "static-token"))

      headers = provider.sign_headers("POST", "/model/anthropic.claude-haiku/converse", "{}")

      headers["Authorization"].should contain("Credential=static-key/")
      headers["X-Amz-Security-Token"].should eq("static-token")
    end

    it "signs with a credential provider instead of configured static credentials" do
      config = bedrock_config(api_key: "static-key", secret_key: "static-secret", session_token: "static-token",
        credential_provider: BedrockSpec::Credentials.new(BedrockSpec.credentials))

      headers = Bedrock.new(config).sign_headers("POST", "/model/anthropic.claude-haiku/converse", "{}")

      headers["Authorization"].should contain("Credential=provider-key/")
      headers["X-Amz-Security-Token"].should eq("provider-token")
    end

    it "matches known SigV4 signatures" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))
      runtime = "https://bedrock-runtime.us-east-1.amazonaws.com"

      headers = provider.sign_headers("POST", "/model/amazon.nova-2-lite-v1:0/converse", "{}", base_url: runtime)

      headers["X-Amz-Date"].should eq("20261002T141202Z")
      headers["X-Amz-Content-Sha256"].should eq(Digest::SHA256.hexdigest("{}"))
      headers["Content-Type"].should eq("application/json")
      headers.has_key?("X-Amz-Security-Token").should be_false
      headers["Authorization"].should eq(
        "AWS4-HMAC-SHA256 Credential=key/20261002/us-east-1/bedrock/aws4_request, " \
        "SignedHeaders=host;x-amz-content-sha256;x-amz-date, " \
        "Signature=0dac62ed8de1db6b958a1ee26d8eb2a926d219b8cafaac12dceb8835f3c3f68a")
    end

    it "signs a session token among the signed headers" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret", session_token: "token"))

      headers = provider.sign_headers("POST", "/model/amazon.nova-2-lite-v1:0/converse", "{}")

      headers["Authorization"].should contain("SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token,")
      BedrockSpec.signature(headers["Authorization"]).should eq(
        "3d2ad00456e6c13767b053491e62dbefbb5c0bd66e0fc1be2bb6d1084db5fb0c")
    end

    it "signs an escaped ARN as one segment, encoding its escape again" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))
      path = "/model/arn:aws:bedrock:us-west-2:123:application-inference-profile%2Fp/converse"

      BedrockSpec.signature(provider.sign_headers("POST", path, "{}")["Authorization"]).should eq(
        "0b5d48ff34869a055cfd1b5152fe4cd8a290d20a4ca9650ab34a574ac70abc2a")
    end

    it "sorts and encodes the query string, leaving the tilde unescaped" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))
      path = "/inference-profiles?b=2&a=1&c=hello%20world&tag=z&tag=a&t=a~b"

      headers = provider.sign_headers("GET", path, "", base_url: "https://bedrock.us-east-1.amazonaws.com")

      BedrockSpec.signature(headers["Authorization"]).should eq(
        "01d5544bf29608702215591542a617155e5029d27afdd69b9bd2041726e0b6ce")
    end

    it "treats a missing path as the root and a missing query string as empty" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))
      root = provider.sign_headers("GET", "/", "")["Authorization"]

      ["", "/?", "?"].each { |path| provider.sign_headers("GET", path, "")["Authorization"].should eq(root) }
    end

    it "prefixes a relative path with a slash and signs for the named service" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))

      headers = provider.sign_headers("GET", "v1/models", "", base_url: provider.mantle_api_base,
        service: Bedrock::Mantle::SIGNING_SERVICE)

      headers["Authorization"].should contain("/bedrock-mantle/aws4_request")
      BedrockSpec.signature(headers["Authorization"]).should eq(
        "fc3ff3b06b84f4f8c4f57dee0ef5a3991fc52840cf80ace4fe672ddf49cd498b")
    end

    it "leaves the default port of each scheme out of the signed host" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))
      default_port = "c5df15b51f2b338c16c4328e4decb8ebac44419372f07d17f3b23571e6470f72"

      {"https://gateway.example.test", "https://gateway.example.test:443", "http://gateway.example.test:80"}.each do |base|
        BedrockSpec.signature(provider.sign_headers("POST", "/rerank", "{}", base_url: base)["Authorization"])
          .should eq(default_port)
      end
    end

    it "keeps a port that is not the default of its scheme" do
      provider = Bedrock.new(bedrock_config(api_key: "key", secret_key: "secret"))

      BedrockSpec.signature(provider.sign_headers("POST", "/rerank", "{}",
        base_url: "https://gateway.example.test:80")["Authorization"])
        .should eq("62b863baba94a7d0a17fd01b44385ae722aeaaddc751d4332e19bbada41bc3fb")
    end
  end

  describe "#protocol_for" do
    it "routes Titan text embedding models to the Titan text embedding protocol" do
      provider = static_provider
      %w[amazon.titan-embed-g1-text-02 amazon.titan-embed-text-v1 amazon.titan-embed-text-v2:0].each do |id|
        embed_protocol(provider, id).should eq(Bedrock.protocols["titan_text_embeddings"])
      end
    end

    it "routes Titan multimodal, Cohere, and Nova embedding models to their protocols" do
      provider = static_provider
      embed_protocol(provider, "amazon.titan-embed-image-v1").should eq(Bedrock.protocols["titan_multimodal_embeddings"])
      %w[cohere.embed-english-v3 us.cohere.embed-v4:0].each do |id|
        embed_protocol(provider, id).should eq(CrystalLLM::Protocols::InvokeModel::CohereEmbeddings)
      end
      %w[amazon.nova-2-multimodal-embeddings-v1:0 us.amazon.nova-2-multimodal-embeddings-v1:0].each do |id|
        embed_protocol(provider, id).should eq(CrystalLLM::Protocols::InvokeModel::NovaEmbeddings)
      end
    end

    it "raises clearly for unsupported Bedrock embedding models" do
      expect_raises(CrystalLLM::Error, /Bedrock embeddings are not supported/) do
        embed_protocol(static_provider, "vendor.unknown-embed")
      end
    end

    it "routes images, reranking, video, moderation, and Voxtral transcription" do
      provider = static_provider
      request = ->(operation : String) { CrystalLLM::Provider::Request.new(operation: operation) }

      provider.protocol_for(model("us.stability.sd3-5-large-v1:0"), request.call("paint"))
        .should eq(CrystalLLM::Protocols::InvokeModel::StabilityImages)
      expect_raises(CrystalLLM::Error, /image generation is not supported/) do
        provider.protocol_for(model("amazon.nova-canvas-v1:0"), request.call("paint"))
      end
      provider.protocol_for(model("amazon.rerank-v1:0"), request.call("rerank")).should eq(CrystalLLM::Protocols::Bedrock::Rerank)
      provider.protocol_for(model("luma.ray-v2:0"), request.call("animate")).should eq(CrystalLLM::Protocols::Bedrock::AsyncVideos)
      expect_raises(CrystalLLM::Error, /video generation is not supported/) do
        provider.protocol_for(model("amazon.nova-reel-v1:0"), request.call("animate"))
      end
      provider.protocol_for(nil, request.call("moderate")).should eq(CrystalLLM::Protocols::Bedrock::Guardrails)
      provider.protocol_for(model("mistral.voxtral-small-24b-2507"), request.call("transcribe"))
        .should eq(Bedrock::Mantle::Voxtral)
    end

    it "routes versioned and regional Claude ids to the Anthropic Messages protocol" do
      provider = static_provider
      %w[
        anthropic.claude-3-5-haiku-20241022-v1:0
        eu.anthropic.claude-sonnet-5-5
        global.anthropic.claude-haiku-4-5-20251001-v1:0
        arn:aws:bedrock:eu-central-1:123:inference-profile/eu.anthropic.claude-sonnet-5-5
      ].each { |id| chat_protocol(provider, id).should eq(provider.protocols["anthropic"]) }
    end

    it "keeps other model families and application inference profiles on Converse" do
      provider = static_provider
      %w[amazon.nova-2-lite-v1:0 arn:aws:bedrock:us-west-2:123:application-inference-profile/p].each do |id|
        chat_protocol(provider, id).should eq(provider.protocols["converse"])
      end
    end

    it "routes un-versioned anthropic ids to Mantle, and other un-versioned ids to Mantle Responses" do
      provider = static_provider
      chat_protocol(provider, "anthropic.claude-opus-5").should eq(Bedrock::Mantle::Anthropic)
      chat_protocol(provider, "openai.gpt-oss-20b").should eq(Bedrock::Mantle::Responses)
    end
  end

  describe "model id path encoding" do
    arn = "arn:aws:bedrock:us-west-2:123:application-inference-profile/p"

    it "keeps an application inference profile ARN as a single path segment" do
      converse = BedrockSpec.converse(model(arn))
      converse.completion_url.should eq("/model/arn:aws:bedrock:us-west-2:123:application-inference-profile%2Fp/converse")
      converse.stream_url.should eq("/model/arn:aws:bedrock:us-west-2:123:application-inference-profile%2Fp/converse-stream")
    end

    it "leaves ordinary model ids (including a \":\" version suffix) unchanged" do
      BedrockSpec.converse(model("us.anthropic.claude-sonnet-4-5-20250929-v1:0")).completion_url
        .should eq("/model/us.anthropic.claude-sonnet-4-5-20250929-v1:0/converse")
    end
  end

  describe "signed requests" do
    it "signs a GET and decodes its JSON response" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"modelSummaries": []}))) do |base, requests|
        provider = BedrockSpec.provider
        response = provider.signed_get(base, "/foundation-models")

        response.body.should eq(JSON.parse(%({"modelSummaries": []})))
        requests.first.resource.should eq("/foundation-models")
        requests.first.headers["Authorization"].should match(/\AAWS4-HMAC-SHA256 Credential=key/)
      end
    end

    it "signs a POST over the serialized payload and decodes its JSON response" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"status": "Submitted"}))) do |base, requests|
        response = BedrockSpec.provider.signed_post(base, "/batch", BedrockSpec.h(%({"key": "value"})))

        response.body["status"].should eq("Submitted")
        requests.first.body.should eq(%({"key":"value"}))
        requests.first.headers["Content-Type"].should eq("application/json")
        requests.first.headers["X-Amz-Content-Sha256"].should eq(Digest::SHA256.hexdigest(%({"key":"value"})))
      end
    end

    it "raises the mapped error for a failed signed request" do
      handler = BedrockSpec.json_handler(%({"message": "not allowed"}), status: 403)
      BedrockSpec.with_server(handler) do |base, _requests|
        expect_raises(CrystalLLM::ForbiddenError, /not allowed/) { BedrockSpec.provider.signed_get(base, "/x") }
      end
    end

    it "serializes a chat request once and sends the bytes it signed" do
      BedrockSpec.with_server(BedrockSpec.json_handler(BedrockSpec.converse_reply)) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(base))
        message = provider.complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools, temperature: nil,
          model: model("amazon.nova-2-lite-v1:0"))

        message.content.should eq("Hi")
        request = requests.first
        request.resource.should eq("/model/amazon.nova-2-lite-v1:0/converse")
        request.headers["X-Amz-Content-Sha256"].should eq(Digest::SHA256.hexdigest(request.body))
        BedrockSpec.signature(request.headers["Authorization"]).should eq(BedrockSpec.expected_signature("POST",
          "#{base}#{request.resource}", request.headers["X-Amz-Date"], request.body))
      end
    end
  end

  # ruby_llm runs these on Faraday 1, which hands over a body before its
  # status; the outcomes hold here as well.
  describe "streaming" do
    # A frame starts with its length, so a 123-byte frame starts with "\0\0\0{".
    frame_of_123_bytes = ->(build : Proc(String, Bytes)) do
      (0..123).map { |size| build.call("." * size) }.find! { |encoded| encoded.size == 123 }
    end

    stream_converse = ->(base : String, chunks : Array(String)) do
      BedrockSpec.provider(BedrockSpec.config(base, max_retries: 0)).complete([BedrockSpec.user("Hello")],
        tools: BedrockSpec.tools, temperature: nil, model: model("amazon.nova-2-lite-v1:0")) do |chunk|
        chunks << chunk.content.to_s
      end
    end

    it "streams an answer whose first frame starts with \"{\" after its zero bytes" do
      first = frame_of_123_bytes.call(->(padding : String) {
        BedrockSpec.frame({":event-type" => "contentBlockDelta", ":message-type" => "event"},
          {contentBlockIndex: 0, delta: {text: "Hi#{padding}"}}.to_json)
      })
      body = BedrockSpec.join(first, BedrockSpec.event("messageStop", {stopReason: "end_turn"}),
        BedrockSpec.event("metadata", {usage: {inputTokens: 3, outputTokens: 1}}))
      BedrockSpec.with_server(BedrockSpec.stream_handler(body)) do |base, _requests|
        chunks = [] of String
        stream_converse.call(base, chunks)

        first[0, 4].should eq(Bytes[0, 0, 0, 123])
        chunks.join.should start_with("Hi")
      end
    end

    it "raises RateLimitError for a throttlingException frame that starts with \"{\" after its zero bytes" do
      throttled = frame_of_123_bytes.call(->(padding : String) {
        BedrockSpec.exception("throttlingException", {message: "Too many requests#{padding}"}.to_json)
      })
      BedrockSpec.with_server(BedrockSpec.stream_handler(throttled)) do |base, _requests|
        expect_raises(CrystalLLM::RateLimitError, /Too many requests/) { stream_converse.call(base, [] of String) }
      end
    end

    {400 => {"ValidationException", CrystalLLM::BadRequestError},
     403 => {"AccessDeniedException", CrystalLLM::ForbiddenError},
     429 => {"ThrottlingException", CrystalLLM::RateLimitError}}.each do |status, (type, error_class)|
      it "raises #{error_class} for a #{status} #{type} from converse-stream" do
        reply = BedrockSpec.json_handler({message: "#{type} message"}.to_json, status, {"x-amzn-ErrorType" => type})
        BedrockSpec.with_server(reply) do |base, _requests|
          error = expect_raises(CrystalLLM::Error, "#{type} message") { stream_converse.call(base, [] of String) }
          error.class.should eq(error_class)
        end
      end
    end

    it "raises the error a JSON body sent as a success reports" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"message": "Service overloaded"}))) do |base, _requests|
        expect_raises(CrystalLLM::ServerError, "Service overloaded") { stream_converse.call(base, [] of String) }
      end
    end

    it "calls a success body that is neither JSON nor an event stream unreadable" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"message": "cut off))) do |base, _requests|
        expect_raises(CrystalLLM::Error, "Bedrock returned an unreadable event stream") do
          stream_converse.call(base, [] of String)
        end
      end
    end
  end

  # An addition: AWS answers 424 when a model fails on its side.
  it "raises a ServerError for a 424" do
    reply = BedrockSpec.json_handler(%({"message": "The model failed"}), 424)
    BedrockSpec.with_server(reply) do |base, _requests|
      expect_raises(CrystalLLM::ServerError, "The model failed") do
        BedrockSpec.provider(BedrockSpec.config(base, max_retries: 0)).complete([BedrockSpec.user("Hello")],
          tools: BedrockSpec.tools, temperature: nil, model: model("amazon.nova-2-lite-v1:0"))
      end
    end
  end

  describe "retried requests" do
    # The first attempt fails once SigV4's five-minute window has passed.
    fail_once = ->(body : String, content_type : String) do
      ->(context : HTTP::Server::Context, index : Int32) do
        if index == 1
          BedrockSpec.now += 6.minutes
          TransportSpec.json(context, 503, %({"message": "busy"}))
        else
          context.response.content_type = content_type
          context.response.print(body)
        end
        nil
      end
    end

    it "signs a chat retry when it is sent, over the body it sends" do
      BedrockSpec.with_server(fail_once.call(BedrockSpec.converse_reply, "application/json")) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(base))
        message = provider.complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools, temperature: nil,
          model: model("amazon.nova-2-lite-v1:0"))

        message.content.should eq("Hi")
        requests.map(&.headers["X-Amz-Date"]).should eq(%w[20261002T141202Z 20261002T141802Z])
        last = requests.last
        BedrockSpec.signature(last.headers["Authorization"]).should eq(BedrockSpec.expected_signature("POST",
          "#{base}#{last.resource}", "20261002T141802Z", last.body))
        requests.first.headers["Authorization"].should_not eq(last.headers["Authorization"])
      end
    end

    it "signs a converse-stream retry when it is sent" do
      events = BedrockSpec.join(
        BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hi"}}),
        BedrockSpec.event("messageStop", {stopReason: "end_turn"}),
        BedrockSpec.event("metadata", {usage: {inputTokens: 3, outputTokens: 1}}))
      BedrockSpec.with_server(fail_once.call(String.new(events), "application/vnd.amazon.eventstream")) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(base))
        chunks = [] of String
        message = provider.complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools, temperature: nil,
          model: model("amazon.nova-2-lite-v1:0")) { |chunk| chunks << chunk.content.to_s }

        chunks.join.should eq("Hi")
        message.tokens.input.should eq(3)
        message.finish_reason.should eq("stop")
        requests.last.resource.should eq("/model/amazon.nova-2-lite-v1:0/converse-stream")
        requests.last.headers["Accept"].should eq("application/vnd.amazon.eventstream")
        requests.map(&.headers["X-Amz-Date"]).should eq(%w[20261002T141202Z 20261002T141802Z])
      end
    end

    it "reraises a connection error from a converse-stream block without retrying" do
      body = BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hi"}})
      BedrockSpec.with_server(BedrockSpec.stream_handler(body)) do |base, requests|
        original = CrystalLLM::ConnectionError.new("consumer failed")
        error = expect_raises(CrystalLLM::ConnectionError) do
          BedrockSpec.provider(BedrockSpec.config(base)).complete([BedrockSpec.user("Hello")],
            tools: BedrockSpec.tools, temperature: nil, model: model("amazon.nova-2-lite-v1:0")) { |_chunk| raise original }
        end

        error.should be(original)
        requests.size.should eq(1)
      end
    end

    it "signs a count-tokens retry when it is sent" do
      BedrockSpec.with_server(fail_once.call(%({"inputTokens": 7}), "application/json")) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(base))
        provider.count_tokens([BedrockSpec.user("Hello")], model: model("amazon.nova-2-lite-v1:0")).should eq(7)

        requests.last.resource.should eq("/model/amazon.nova-2-lite-v1:0/count-tokens")
        requests.map(&.headers["X-Amz-Date"]).should eq(%w[20261002T141202Z 20261002T141802Z])
      end
    end

    it "drops a session token the retry is no longer signed with" do
      BedrockSpec.with_server(fail_once.call(BedrockSpec.converse_reply, "application/json")) do |base, requests|
        config = BedrockSpec.config(base)
        config.bedrock_credential_provider = BedrockSpec::Credentials.new(
          BedrockSpec.credentials("key", "secret", "sts-token"), BedrockSpec.credentials("key", "secret", nil))
        BedrockSpec.provider(config).complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools,
          temperature: nil, model: model("amazon.nova-2-lite-v1:0"))

        requests.map(&.headers["X-Amz-Security-Token"]?).should eq(["sts-token", nil])
        requests.last.headers["Authorization"].should contain("SignedHeaders=host;x-amz-content-sha256;x-amz-date,")
      end
    end

    it "signs an escaped inference profile ARN path the way the request sends it" do
      arn = "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/abc123"
      BedrockSpec.with_server(fail_once.call(BedrockSpec.converse_reply, "application/json")) do |base, requests|
        BedrockSpec.provider(BedrockSpec.config(base)).complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools,
          temperature: nil, model: CrystalLLM::Model.default(arn, "bedrock"))

        last = requests.last
        last.resource.should eq("/model/#{arn.gsub("/", "%2F")}/converse")
        BedrockSpec.signature(last.headers["Authorization"]).should eq(BedrockSpec.expected_signature("POST",
          "#{base}#{last.resource}", "20261002T141802Z", last.body))
      end
    end

    it "signs a mantle retry for the bedrock-mantle service" do
      reply = {id: "msg_1", type: "message", role: "assistant", model: "anthropic.claude-sonnet-5",
               content: [{type: "text", text: "Hi"}], stop_reason: "end_turn",
               usage: {input_tokens: 3, output_tokens: 1}}.to_json
      BedrockSpec.with_server(fail_once.call(reply, "application/json")) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
        message = provider.complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools, temperature: nil,
          model: CrystalLLM::Model.default("anthropic.claude-sonnet-5", "bedrock"))

        message.content.should eq("Hi")
        last = requests.last
        last.resource.should eq("/anthropic/v1/messages")
        last.headers["Anthropic-Version"].should eq("2023-06-01")
        last.headers["Authorization"].should contain("/bedrock-mantle/aws4_request")
        BedrockSpec.signature(last.headers["Authorization"]).should eq(BedrockSpec.expected_signature("POST",
          "#{base}#{last.resource}", "20261002T141802Z", last.body, service: "bedrock-mantle"))
      end
    end

    it "signs a video status retry when it is sent" do
      job_id = "arn:aws:bedrock:us-east-1:123456789012:async-invoke/abc123"
      BedrockSpec.with_server(fail_once.call(%({"status": "InProgress"}), "application/json")) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(base))
        protocol = CrystalLLM::Protocols::Bedrock::AsyncVideos.new(provider, model("luma.ray-v2:0"))

        CrystalLLM::VideoJob.new(id: job_id, protocol: protocol, model: "luma.ray-v2:0").refresh.pending?.should be_true

        requests.last.resource.should eq("/async-invoke/#{URI.encode_www_form(job_id)}")
        requests.map(&.headers["X-Amz-Date"]).should eq(%w[20261002T141202Z 20261002T141802Z])
        BedrockSpec.signature(requests.last.headers["Authorization"]).should eq(BedrockSpec.expected_signature("GET",
          "#{base}#{requests.last.resource}", "20261002T141802Z", ""))
      end
    end
  end

  describe "the connection, on a port and under a path" do
    reply = BedrockSpec.json_handler(BedrockSpec.converse_reply)

    expect_signed = ->(base : String, request : TransportSpec::Request, target : String, service : String) do
      request.resource.should eq(target)
      request.headers["Host"].should eq(URI.parse(base).host.to_s + ":" + URI.parse(base).port.to_s)
      BedrockSpec.signature(request.headers["Authorization"]).should eq(BedrockSpec.expected_signature(
        request.method, "#{base.sub(/\/[^\/]*\z/, "")}#{request.resource}", request.headers["X-Amz-Date"],
        request.body, service: service))
    end

    it "keeps the path and signs what a chat sends" do
      BedrockSpec.with_server(reply) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config("#{base}/bedrock"))
        provider.complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools, temperature: nil,
          model: model("us.amazon.nova-2-lite-v1:0"))

        expect_signed.call("#{base}/bedrock", requests.first, "/bedrock/model/us.amazon.nova-2-lite-v1:0/converse", "bedrock")
      end
    end

    it "keeps a model id with colons and an escaped ARN as they are sent" do
      BedrockSpec.with_server(reply) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config("#{base}/bedrock"))
        provider.connection.post("/model/us.anthropic.claude-haiku-4-5-20251001-v1:0/invoke", "{}")
        provider.connection.post("/model/arn:aws:bedrock:us-east-1:123:application-inference-profile%2Fp/converse", "{}")

        expect_signed.call("#{base}/bedrock", requests[0],
          "/bedrock/model/us.anthropic.claude-haiku-4-5-20251001-v1:0/invoke", "bedrock")
        expect_signed.call("#{base}/bedrock", requests[1],
          "/bedrock/model/arn:aws:bedrock:us-east-1:123:application-inference-profile%2Fp/converse", "bedrock")
      end
    end

    it "keeps the path on GET requests with escaped segments, the agent connection, and the mantle connection" do
      BedrockSpec.with_server(reply) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config("#{base}/bedrock", mantle_api_base: "#{base}/mantle"))
        provider.connection.get("/async-invoke/#{URI.encode_www_form("arn:aws:bedrock:job/abc")}")
        provider.agent_connection.post("/rerank", "{}")
        provider.mantle_connection.post("v1/chat/completions", "{}")

        expect_signed.call("#{base}/bedrock", requests[0], "/bedrock/async-invoke/arn%3Aaws%3Abedrock%3Ajob%2Fabc", "bedrock")
        expect_signed.call("#{base}/bedrock", requests[1], "/bedrock/rerank", "bedrock")
        expect_signed.call("#{base}/mantle", requests[2], "/mantle/v1/chat/completions", "bedrock-mantle")
      end
    end

    it "shares the mantle and agent connections between providers" do
      config = BedrockSpec.config("http://127.0.0.1:9/bedrock", mantle_api_base: "http://127.0.0.1:9/mantle")
      first = BedrockSpec.provider(config)
      second = BedrockSpec.provider(config.dup)

      second.mantle_connection.connection.should be(first.mantle_connection.connection)
      second.agent_connection.connection.should be(first.agent_connection.connection)
      first.mantle_connection.connection.should_not be(first.connection.connection)
    end

    it "keeps the path on the control plane and signs the path and query it sends" do
      BedrockSpec.with_server(reply) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config("#{base}/bedrock", mantle_api_base: "#{base}/mantle"))
        provider.signed_post(provider.control_api_base, "/model-invocation-job", BedrockSpec.h(%({"jobName": "job"})))
        provider.signed_get(provider.control_api_base, "/inference-profiles?typeEquals=SYSTEM_DEFINED&nextToken=a%2Bb%3D")
        provider.signed_get(provider.mantle_api_base, "v1/models", service: "bedrock-mantle")

        expect_signed.call("#{base}/bedrock", requests[0], "/bedrock/model-invocation-job", "bedrock")
        requests[1].resource.should start_with("/bedrock/inference-profiles?")
        expect_signed.call("#{base}/bedrock", requests[1], requests[1].resource, "bedrock")
        URI.parse(requests[1].resource).query_params.to_h.should eq({"typeEquals" => "SYSTEM_DEFINED", "nextToken" => "a+b="})
        expect_signed.call("#{base}/mantle", requests[2], "/mantle/v1/models", "bedrock-mantle")
      end
    end

    it "sends the request headers unsigned beside a control plane signature" do
      BedrockSpec.with_server(reply) do |base, requests|
        config = BedrockSpec.config("#{base}/bedrock")
        config.request_headers = {"X-Gateway-Key" => "gw-secret", "Authorization" => "Bearer gateway"}
        provider = BedrockSpec.provider(config)
        provider.signed_get(provider.control_api_base, "/foundation-models")

        expect_signed.call("#{base}/bedrock", requests[0], "/bedrock/foundation-models", "bedrock")
        requests[0].headers["X-Gateway-Key"].should eq("gw-secret")
        requests[0].headers["Authorization"].should_not contain("x-gateway-key")
      end
    end

    it "signs a query on the base of a control plane or connection request" do
      BedrockSpec.with_server(reply) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config("#{base}/bedrock?tenant=a"))
        provider.signed_get("#{base}/bedrock?tenant=a", "/foundation-models")
        provider.connection.post("/rerank", "{}")

        expect_signed.call("#{base}/bedrock", requests[0], "/bedrock/foundation-models?tenant=a", "bedrock")
        expect_signed.call("#{base}/bedrock", requests[1], "/bedrock/rerank?tenant=a", "bedrock")
      end
    end

    it "treats a trailing slash on the base like its absence" do
      BedrockSpec.with_server(reply) do |base, requests|
        BedrockSpec.provider(BedrockSpec.config("#{base}/bedrock/")).connection
          .post("/model/us.amazon.nova-2-lite-v1:0/converse", "{}")

        expect_signed.call("#{base}/bedrock", requests[0], "/bedrock/model/us.amazon.nova-2-lite-v1:0/converse", "bedrock")
      end
    end
  end

  describe "endpoints" do
    it "derives each endpoint from the region and refuses one that includes a path CrystalLLM adds" do
      provider = static_provider
      provider.api_base.should eq("https://bedrock-runtime.us-east-1.amazonaws.com")
      provider.control_api_base.should eq("https://bedrock.us-east-1.amazonaws.com")
      provider.agent_api_base.should eq("https://bedrock-agent-runtime.us-east-1.amazonaws.com")
      provider.mantle_api_base.should eq("https://bedrock-mantle.us-east-1.api.aws")
      provider.models_api_base.should eq("https://bedrock.us-east-1.amazonaws.com")
      provider.models_url.should eq("/foundation-models")

      config = BedrockSpec.config("https://gateway.example.test/model/x")
      expect_raises(CrystalLLM::ConfigurationError, /without \/model\/x/) { Bedrock.new(config) }
    end

    it "prefers an explicitly configured models base" do
      Bedrock.new(BedrockSpec.config("https://bedrock.example.test")).models_api_base.should eq("https://bedrock.example.test")
    end

    it "names guardrails and rerank models, and digests the batch bucket as the account" do
      config = BedrockSpec.config
      provider = Bedrock.new(config)
      provider.account_identity.should be_nil
      expect_raises(CrystalLLM::ConfigurationError, /bedrock_guardrail_id and bedrock_guardrail_version/) do
        provider.guardrail_url
      end
      provider.rerank_model_arn("amazon.rerank-v1:0").should eq("arn:aws:bedrock:us-east-1::foundation-model/amazon.rerank-v1:0")
      provider.rerank_model_arn("arn:aws:bedrock:x").should eq("arn:aws:bedrock:x")
      provider.batch_cost_multiplier(model: model("amazon.nova-2-lite-v1:0"), component: CrystalLLM::Cost::Component::Input)
        .should eq(0.5)

      config.bedrock_guardrail_id = "guard rail"
      config.bedrock_guardrail_version = "1"
      config.bedrock_batch_s3_uri = "s3://bucket/prefix"
      provider = Bedrock.new(config)
      provider.guardrail_url.should eq("/guardrail/guard+rail/version/1/apply")
      provider.account_identity.should eq(Digest::SHA256.hexdigest("s3://bucket/prefix"))
    end
  end

  describe "listing models" do
    it "merges the Converse and mantle catalogs, using the listed inference profiles" do
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        body = case context.request.path
               when "/foundation-models"
                 {modelSummaries: [
                   {modelId: "meta.llama4-v1:0", modelName: "Llama 4", providerName: "Meta",
                    inferenceTypesSupported: ["INFERENCE_PROFILE"], inputModalities: ["TEXT"], outputModalities: ["TEXT"]},
                   {modelId: "openai.gpt-oss-20b", modelName: "gpt-oss-20b", providerName: "OpenAI",
                    inferenceTypesSupported: ["ON_DEMAND"]},
                 ]}.to_json
               when "/inference-profiles"
                 {inferenceProfileSummaries: [{inferenceProfileId: "us.meta.llama4-v1:0"}]}.to_json
               else
                 {data: [{id: "openai.gpt-oss-20b", created: 1_764_460_800}, {id: "zai.glm-5"}]}.to_json
               end
        TransportSpec.json(context, 200, body)
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        models = BedrockSpec.provider(BedrockSpec.config(base, mantle_api_base: base)).list_models

        models.map(&.id).should eq(%w[us.meta.llama4-v1:0 openai.gpt-oss-20b zai.glm-5])
        models[1].metadata["endpoint"].should eq("mantle")
        models[1].metadata["inference_types"].should eq(JSON.parse(%(["ON_DEMAND"])))
        models[2].created_at.should be_nil
        requests.map { |request| URI.parse(request.resource).path }.should eq(["/foundation-models", "/inference-profiles", "/v1/models"])
        requests[1].resource.should contain("typeEquals=SYSTEM_DEFINED")
        requests[2].headers["Authorization"].should contain("/bedrock-mantle/aws4_request")
      end
    end
  end
end

describe CrystalLLM::Providers::Bedrock::Capabilities do
  it "includes documented tool choice for Nova 2 Lite and its US inference profile" do
    %w[amazon.nova-2-lite-v1:0 us.amazon.nova-2-lite-v1:0].each do |id|
      capabilities = Bedrock::Capabilities.augment(["function_calling"], model_id: id)

      capabilities.should contain("tool_choice")
      capabilities.should_not contain("parallel_tool_calls")
      capabilities.should_not contain("structured_output")
    end
  end

  it "does not infer tool controls for another model" do
    Bedrock::Capabilities.augment([] of String, model_id: "amazon.titan-embed-text-v2:0").should eq([] of String)
  end

  it "does not change the source capability list" do
    original = ["function_calling"]
    Bedrock::Capabilities.augment(original, model_id: "amazon.nova-2-lite-v1:0")
    original.should eq(["function_calling"])
  end
end

describe CrystalLLM::Providers::Bedrock::Models do
  summary = BedrockSpec.h(<<-JSON)
    {
      "modelId": "anthropic.claude-haiku-4-5-20251001-v1:0",
      "modelName": "Claude Haiku 4.5",
      "modelArn": "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-haiku-4-5",
      "providerName": "Anthropic",
      "inputModalities": ["TEXT", "IMAGE"],
      "outputModalities": ["TEXT"],
      "inferenceTypesSupported": ["ON_DEMAND"],
      "responseStreamingSupported": true,
      "description": {"maxContextWindow": "200k"},
      "inferenceAPIsSupported": {"converse": {"streaming": true, "sync": true}},
      "converse": {"maxTokensDefault": 8192, "reasoningSupported": {"embedded": true}}
    }
    JSON

  describe ".models_dev_alias" do
    %w[us.amazon.nova-lite-v1:0 apac.amazon.nova-lite-v1:0].each do |profile_id|
      it "finds the models.dev entry behind #{profile_id}" do
        source = CrystalLLM::Model.build(id: "amazon.nova-lite-v1:0", provider: "bedrock", context_window: 300_000)
        found = Bedrock.models_dev_alias(profile_id, {"bedrock:#{source.id}" => source}).not_nil!

        found.id.should eq(profile_id)
        found.context_window.should eq(300_000)
      end
    end

    it "reads a context window from a :Nk suffix" do
      source = CrystalLLM::Model.build(id: "anthropic.claude-x", provider: "bedrock", context_window: 200_000)
      Bedrock.models_dev_alias("anthropic.claude-x:1000k", {"bedrock:anthropic.claude-x" => source}).not_nil!
        .context_window.should eq(1_000_000)
      Bedrock.models_dev_alias("unknown.model", {} of String => CrystalLLM::Model).should be_nil
    end
  end

  describe "#parse_list_models_response" do
    it "returns an empty list when Bedrock sends no summaries" do
      BedrockSpec.provider.parse_list_models_response(response_of("{}"), "bedrock").should be_empty
    end

    it "maps a model summary onto a Model" do
      found = BedrockSpec.provider.parse_list_models_response(
        response_of({modelSummaries: [summary]}.to_json), "bedrock").first

      found.id.should eq("anthropic.claude-haiku-4-5-20251001-v1:0")
      found.name.should eq("Claude Haiku 4.5")
      found.provider.should eq("bedrock")
      found.family.should eq("anthropic")
      found.created_at.should be_nil
      found.context_window.should eq(200_000)
      found.max_output_tokens.should eq(8192)
      found.modalities.input.should eq(%w[text image])
      found.modalities.output.should eq(["text"])
      found.capabilities.sort.should eq(%w[function_calling reasoning streaming])
      found.metadata["provider_name"].should eq("Anthropic")
      found.metadata["inference_types"].should eq(JSON.parse(%(["ON_DEMAND"])))
    end

    it "prefers modelFamily over the provider name, and leaves the family nil when neither is present" do
      provider = BedrockSpec.provider
      provider.create_model_info(summary.merge({"modelFamily" => JSON::Any.new("claude")}), "bedrock").family
        .should eq("claude")
      provider.create_model_info(summary.reject("modelFamily", "providerName"), "bedrock").family.should be_nil
    end

    it "records the ceiling rather than the default output token count" do
      provider = BedrockSpec.provider
      provider.create_model_info(summary.merge({"converse" => BedrockSpec.j(%({"maxTokensDefault": 8192,
        "maxTokensMaximum": 65536}))}), "bedrock").max_output_tokens.should eq(65_536)
      provider.create_model_info(summary.merge({"converse" => BedrockSpec.j(%({"maxTokensDefault": 4096}))}),
        "bedrock").max_output_tokens.should eq(4096)
    end

    it "region-prefixes ids that are only served through an inference profile" do
      BedrockSpec.provider.create_model_info(summary.merge({"inferenceTypesSupported" => BedrockSpec.j(%(["INFERENCE_PROFILE"]))}),
        "bedrock").id.should eq("us.anthropic.claude-haiku-4-5-20251001-v1:0")
    end
  end

  describe "#normalize_modalities" do
    it "downcases and renames the Bedrock modality vocabulary, treating a missing list as empty" do
      provider = BedrockSpec.provider
      provider.normalize_modalities(BedrockSpec.j(%(["TEXT", "EMBEDDING", "SPEECH", "IMAGE"])))
        .should eq(%w[text embeddings audio image])
      provider.normalize_modalities(nil).should eq([] of String)
    end
  end

  describe "#parse_capabilities" do
    it "claims nothing for a summary that carries no Converse listing" do
      BedrockSpec.provider.parse_capabilities(BedrockSpec.h(%({"modelId": "amazon.titan-text-v1"}))).should be_empty
    end

    it "reads tool use from the Converse listing rather than the converse metadata block" do
      served = BedrockSpec.h(%({"modelId": "meta.llama3-3-70b-instruct-v1:0",
        "inferenceAPIsSupported": {"converse": {"streaming": true, "sync": true}}}))
      BedrockSpec.provider.parse_capabilities(served).should eq(["function_calling"])
    end

    it "claims no tool use for models Converse will not take, and only what the summary claims" do
      embedding = BedrockSpec.h(%({"modelId": "amazon.titan-embed-text-v2:0", "converse": {},
        "inferenceAPIsSupported": {"converse": {"streaming": false, "sync": false}}}))
      BedrockSpec.provider.parse_capabilities(embedding).should be_empty
      nova = BedrockSpec.h(%({"modelId": "amazon.nova-2-lite-v1:0", "responseStreamingSupported": false,
        "converse": {}, "inferenceAPIsSupported": {"converse": {"streaming": true, "sync": true}}}))
      BedrockSpec.provider.parse_capabilities(nova).should eq(["function_calling"])
    end
  end

  describe "#parse_context_window" do
    {
      %({"maxContextWindow": "200k"})    => 200_000_i64,
      %({"maxContextWindow": "128K"})    => 128_000_i64,
      %({"maxContextWindow": "32000"})   => 32_000_i64,
      %({"maxContextWindow": "unknown"}) => nil,
      %({"maxContextWindow": 8192})      => nil,
      %({})                              => nil,
    }.each do |description, expected|
      it "reads #{description} as #{expected.inspect}" do
        BedrockSpec.provider.parse_context_window(BedrockSpec.h(%({"description": #{description}}))).should eq(expected)
      end
    end

    it "ignores a missing description" do
      BedrockSpec.provider.parse_context_window(BedrockSpec::Payload.new).should be_nil
    end
  end

  describe "#region_prefix and #with_region_prefix" do
    it "maps regions to geography prefixes" do
      provider = BedrockSpec.provider
      provider.region_prefix("eu-west-1").should eq("eu")
      provider.region_prefix("ap-southeast-1").should eq("apac")
      provider.region_prefix("us-gov-west-1").should eq("us-gov")
      provider.region_prefix("").should eq("us")
      provider.region_prefix(nil).should eq("us")
    end

    it "rewrites an existing prefix rather than stacking one, and recognises the in geography prefix" do
      provider = BedrockSpec.provider
      provider.with_region_prefix("us.anthropic.claude", "eu-west-1").should eq("eu.anthropic.claude")
      provider.with_region_prefix("anthropic.claude", "eu-west-1").should eq("eu.anthropic.claude")
      provider.with_region_prefix("in.openai.gpt-5.6-luna", "eu-west-1").should eq("eu.openai.gpt-5.6-luna")
      Bedrock::Models.mantle_model_id?("in.openai.gpt-5.6-luna").should be_false
      CrystalLLM::Protocols::Converse::Chat.foundation_model_id("in.openai.gpt-5.6-luna").should eq("openai.gpt-5.6-luna")
    end
  end

  describe "#region_prefix_candidates" do
    it "prefers country profiles where AWS serves them, then the geography, then global" do
      provider = BedrockSpec.provider
      provider.region_prefix_candidates("ap-northeast-1").should eq(%w[jp apac global])
      provider.region_prefix_candidates("ap-southeast-2").should eq(%w[au apac global])
      provider.region_prefix_candidates("ap-southeast-1").should eq(%w[apac global])
      provider.region_prefix_candidates("eu-west-1").should eq(%w[eu global])
    end
  end

  describe "#model_id_with_region" do
    profile_only = BedrockSpec.h(%({"inferenceTypesSupported": ["INFERENCE_PROFILE"]}))

    it "uses a listed profile, the country one first, or synthesizes the geography prefix" do
      provider = BedrockSpec.provider(BedrockSpec.config(region: "ap-northeast-1"))
      provider.model_id_with_region("meta.llama4-v1:0", profile_only, ["apac.meta.llama4-v1:0", "jp.meta.llama4-v1:0"])
        .should eq("jp.meta.llama4-v1:0")
      provider.model_id_with_region("meta.llama4-v1:0", profile_only, ["apac.meta.llama4-v1:0"])
        .should eq("apac.meta.llama4-v1:0")
      provider.model_id_with_region("meta.llama4-v1:0", profile_only, [] of String).should eq("apac.meta.llama4-v1:0")
    end

    it "leaves on-demand models alone" do
      on_demand = BedrockSpec.h(%({"inferenceTypesSupported": ["INFERENCE_PROFILE", "ON_DEMAND"]}))
      BedrockSpec.provider.model_id_with_region("meta.llama4-v1:0", on_demand, [] of String).should eq("meta.llama4-v1:0")
    end
  end

  describe "#inference_profile_ids" do
    it "follows nextToken across pages" do
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        body = index == 1 ? %({"inferenceProfileSummaries": [{"inferenceProfileId": "us.a"}], "nextToken": "t+1"}) : %({"inferenceProfileSummaries": [{"inferenceProfileId": "us.b"}]})
        TransportSpec.json(context, 200, body)
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        BedrockSpec.provider(BedrockSpec.config(base)).inference_profile_ids.should eq(%w[us.a us.b])
        requests[1].resource.should contain("nextToken=t%2B1")
      end
    end

    it "returns nothing when the listing fails" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"message": "denied"}), status: 403)) do |base, _requests|
        BedrockSpec.provider(BedrockSpec.config(base)).inference_profile_ids.should eq([] of String)
      end
    end
  end

  describe ".mantle_model?" do
    it "reads the registry before the id, and treats bare Claude ids as mantle" do
      models = CrystalLLM::Models.new([
        CrystalLLM::Model.build(id: "openai.gpt-oss-20b", provider: "bedrock", metadata: {"endpoint" => JSON::Any.new("mantle")}),
        CrystalLLM::Model.build(id: "qwen.qwen3-next-80b-a3b", provider: "bedrock"),
      ])
      Bedrock::Models.mantle_model?("openai.gpt-oss-20b", models).should be_true
      Bedrock::Models.mantle_model?("qwen.qwen3-next-80b-a3b", models).should be_false
      Bedrock::Models.mantle_model?("vendor.unlisted-model", models).should be_true
      Bedrock::Models.mantle_model?("anthropic.claude-sonnet-5", models).should be_true
      Bedrock::Models.mantle_model?("anthropic.claude-sonnet-4-5-20250929-v1:0", models).should be_false
    end
  end

  describe ".resolve_registry_id" do
    profile = ->(id : String) do
      CrystalLLM::Model.build(id: id, provider: "bedrock",
        metadata: {"inference_types" => JSON.parse(%(["INFERENCE_PROFILE"]))})
    end
    models = CrystalLLM::Models.new([profile.call("us.meta.llama4-maverick-v1:0")])
    config_for = ->(region : String) { BedrockSpec.config(region: region) }

    it "returns the id unchanged without a region, with a region prefix, or without a prefixed entry" do
      Bedrock.resolve_registry_id("meta.llama4-maverick-v1:0", models, config_for.call(""))
        .should eq("meta.llama4-maverick-v1:0")
      Bedrock.resolve_registry_id("us.meta.llama4-maverick-v1:0", models, config_for.call("us-east-1"))
        .should eq("us.meta.llama4-maverick-v1:0")
      Bedrock.resolve_registry_id("meta.unknown-v1:0", models, config_for.call("us-east-1")).should eq("meta.unknown-v1:0")
    end

    it "resolves to the prefixed id when the registry entry is inference-profile only" do
      Bedrock.resolve_registry_id("meta.llama4-maverick-v1:0", models, config_for.call("us-east-1"))
        .should eq("us.meta.llama4-maverick-v1:0")
    end

    it "keeps geography and global profiles, and resolves a bare id to the configured geography" do
      ids = %w[us eu global].map { |prefix| "#{prefix}.anthropic.claude-sonnet-4-5-20250929-v1:0" }
      profiles = CrystalLLM::Models.new(ids.map { |id| profile.call(id) })
      ireland = config_for.call("eu-west-1")

      Bedrock.resolve_registry_id("global.anthropic.claude-sonnet-4-5-20250929-v1:0", profiles, ireland)
        .should eq("global.anthropic.claude-sonnet-4-5-20250929-v1:0")
      Bedrock.resolve_registry_id("us.anthropic.claude-sonnet-4-5-20250929-v1:0", profiles, ireland)
        .should eq("us.anthropic.claude-sonnet-4-5-20250929-v1:0")
      Bedrock.resolve_registry_id("eu.anthropic.claude-sonnet-4-5-20250929-v1:0", profiles, ireland)
        .should eq("eu.anthropic.claude-sonnet-4-5-20250929-v1:0")
      Bedrock.resolve_registry_id("anthropic.claude-sonnet-4-5-20250929-v1:0", profiles, ireland)
        .should eq("eu.anthropic.claude-sonnet-4-5-20250929-v1:0")
    end

    it "resolves to a global or a country profile the registry carries" do
      global = CrystalLLM::Models.new([profile.call("global.anthropic.claude-opus-4-5-20251101-v1:0")])
      Bedrock.resolve_registry_id("anthropic.claude-opus-4-5-20251101-v1:0", global, config_for.call("us-east-1"))
        .should eq("global.anthropic.claude-opus-4-5-20251101-v1:0")
      japan = CrystalLLM::Models.new([profile.call("jp.meta.llama4-maverick-v1:0")])
      Bedrock.resolve_registry_id("meta.llama4-maverick-v1:0", japan, config_for.call("ap-northeast-1"))
        .should eq("jp.meta.llama4-maverick-v1:0")
    end
  end
end
