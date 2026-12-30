# Stubbed requests for the specs of provider operations, in the manner of the
# webmock stubs ruby_llm uses: a local server answers the requests a spec
# stubs, by method, path, and exact query, and each stub keeps the requests it
# got. A request nothing stubs is answered with status 501 and fails the spec.
#
#     StubServer.with("openai") do |context, stubs|
#       request = stubs.on("DELETE", "/v1/files/file_1", {deleted: true})
#       CrystalLLM::UploadedFile.delete("file_1", provider: :openai, context: context)
#       request.count.should eq(1)
#     end
require "./recorded_chat"

module StubServer
  # A reply: a body (JSON unless it is a String of another *content_type*).
  record Reply, status : Int32, body : String | Bytes, headers : Hash(String, String)

  def self.reply(body = nil, *, status : Int32 = 200, content_type : String = "application/json",
                 headers : Hash(String, String) = {} of String => String) : Reply
    text = case body
           when Nil           then ""
           when String, Bytes then body
           else                    body.to_json
           end
    headers = {"Content-Type" => content_type}.merge(headers) unless body.nil?
    Reply.new(status, text, headers)
  end

  # One stubbed request, and the requests it answered. Its replies are used
  # in turn, the last one again once they run out.
  class Stub
    getter requests = [] of TransportSpec::Request
    getter replies : Array(Reply)
    getter method : String
    getter path : String
    getter query : Array({String, String})
    # Only answers a request whose body is this JSON, when set.
    getter json : JSON::Any?

    def initialize(@method, resource : String, @replies, @json = nil)
      @path, @query = Stub.split(resource)
    end

    def self.split(resource : String) : {String, Array({String, String})}
      path, _, query = resource.partition('?')
      pairs = [] of {String, String}
      URI::Params.parse(query) { |name, value| pairs << {name, value} }
      {path, pairs.sort!}
    end

    def matches?(request : TransportSpec::Request) : Bool
      return false unless request.method == @method && {@path, @query} == Stub.split(request.resource)

      expected = @json
      expected.nil? || (!request.body.empty? && JSON.parse(request.body) == expected)
    end

    def count : Int32
      @requests.size
    end

    # The JSON body of the last request it answered.
    def body : JSON::Any
      JSON.parse(@requests.last.body)
    end

    def take(request : TransportSpec::Request) : Reply
      @requests << request
      @replies[{@requests.size, @replies.size}.min - 1]
    end
  end

  class Stubs
    getter stubs = [] of Stub
    getter requests = [] of TransportSpec::Request
    getter unmatched = [] of TransportSpec::Request
    property base = ""

    # Answers *method* requests for *resource*, a path and its query. The
    # latest stub that matches a request answers it.
    def on(method : String, resource : String, body = nil, *, status : Int32 = 200, json = nil,
           content_type : String = "application/json",
           headers : Hash(String, String) = {} of String => String) : Stub
      in_turn(method, resource, [StubServer.reply(body, status: status, content_type: content_type, headers: headers)],
        json: json)
    end

    # The same, answering with each of *replies* in turn.
    def in_turn(method : String, resource : String, replies : Array(Reply), *, json = nil) : Stub
      stub = Stub.new(method, resource, replies, json.nil? ? nil : JSON.parse(json.to_json))
      @stubs << stub
      stub
    end

    def handler : HTTP::Server::Context, Int32 ->
      ->(context : HTTP::Server::Context, count : Int32) do
        request = @requests[count - 1]
        if stub = @stubs.reverse_each.find(&.matches?(request))
          reply = stub.take(request)
          if reply.status == 0
            context.response.@io.as(IO).close
          else
            context.response.status_code = reply.status
            reply.headers.each { |name, value| context.response.headers[name] = value }
            context.response.write(reply.body.to_slice)
          end
        else
          @unmatched << request
          context.response.status_code = 501
          context.response.print("nothing stubs #{request.method} #{request.resource}")
        end
        nil
      end
    end

    # :nodoc:
    def record_into(requests : Array(TransportSpec::Request)) : Nil
      @requests = requests
    end
  end

  # A reply that breaks the connection off without answering.
  def self.dropped : Reply
    Reply.new(0, "", {} of String => String)
  end

  # Where xAI's Management API is while a server runs: under "/management".
  class_property management_base : String? = nil

  # Runs a server with no stubs yet.
  def self.run(& : Stubs ->) : Nil
    stubs = Stubs.new
    TransportSpec.with_server(->(context : HTTP::Server::Context, count : Int32) { stubs.handler.call(context, count) }) do |base, requests|
      stubs.record_into(requests)
      stubs.base = base
      self.management_base = "#{base}/management/v1"
      begin
        yield stubs
      ensure
        self.management_base = nil
      end
    end
    return if stubs.unmatched.empty?

    fail "Nothing stubs:\n" + stubs.unmatched.join('\n') { |request| "#{request.method} #{request.resource} #{request.body}" }
  end

  # The same, yielding a Context whose *provider* talks to it too.
  def self.with(provider : String, & : CrystalLLM::Context, Stubs ->) : Nil
    run do |stubs|
      context = CrystalLLM.context { |config| configure(provider, stubs.base, config) }
      yield context, stubs
    end
  end

  # Registers *provider* and points *config* at the server at *base*, with
  # the key "test-key" and no retries.
  def self.configure(provider : String, base : String, config : CrystalLLM::Configuration = CrystalLLM.config) : Nil
    config.max_retries = 0
    case provider
    when "mistral"
      CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
      config.mistral_api_key = "test-key"
      config.mistral_api_base = "#{base}/v1"
    when "deepseek"
      CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
      config.deepseek_api_key = "test-key"
      config.deepseek_api_base = base
    when "moonshot"
      CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)
      config.moonshot_api_key = "test-key"
      config.moonshot_api_base = "#{base}/v1"
    when "zai"
      CrystalLLM::Provider.register(:zai, CrystalLLM::Providers::ZAI)
      config.zai_api_key = "test-key"
      config.zai_api_base = "#{base}/api/paas/v4"
    when "minimax"
      CrystalLLM::Provider.register(:minimax, CrystalLLM::Providers::MiniMax)
      config.minimax_api_key = "test-key"
      config.minimax_api_base = "#{base}/anthropic"
    when "meta"
      CrystalLLM::Provider.register(:meta, CrystalLLM::Providers::Meta)
      config.meta_api_key = "test-key"
      config.meta_api_base = "#{base}/v1"
    when "deepgram"
      CrystalLLM::Provider.register(:deepgram, CrystalLLM::Providers::Deepgram)
      config.deepgram_api_key = "test-key"
      config.deepgram_api_base = base
    when "ollama"
      CrystalLLM::Provider.register(:ollama, CrystalLLM::Providers::Ollama)
      config.ollama_api_base = "#{base}/v1"
    when "ollama_cloud"
      CrystalLLM::Provider.register(:ollama_cloud, CrystalLLM::Providers::OllamaCloud)
      config.ollama_cloud_api_key = "test-key"
      config.ollama_cloud_api_base = "#{base}/v1"
    else
      RecordedChat.configure(provider, base, config)
    end
  end
end

# Spec-only: the Management API is not configurable, and goes to the stub
# server while one runs.
class CrystalLLM::Providers::XAI
  private def management_api_base : String
    StubServer.management_base || previous_def
  end
end

# Upload records that remember which files they were told to forget.
class StubRecords < CrystalLLM::Protocol::StoredUploads::Records
  getter forgotten = [] of {String, String, String}

  def forget(id : String, *, provider : String, account : String) : Nil
    @forgotten << {id, provider, account}
  end

  # Installs new records while the block runs.
  def self.use(& : StubRecords ->) : Nil
    records = new
    CrystalLLM::Protocol::StoredUploads.records = records
    begin
      yield records
    ensure
      CrystalLLM::Protocol::StoredUploads.records = nil
    end
  end
end
