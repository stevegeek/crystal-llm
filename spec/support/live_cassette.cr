# Replays a cassette ruby_llm recorded for a live example whose requests go
# to several endpoints. Unlike `RecordedChat`, which serves the responses in
# order, each request is answered, as VCR does, by the first recorded
# interaction of its method, path, and query that has not been used yet; one
# that was not recorded fails the example.
#
#     LiveCassette.with("vectorstore_with_openai_...", "openai") do |context, requests|
#       CrystalLLM::VectorStore.create("Docs", provider: :openai, context: context)
#     end
require "./stub_server"

module LiveCassette
  # Where a recorded URL a response header names is on the local server.
  private def self.local_url(value : String, base : String) : String
    uri = URI.parse(value)
    "#{base}#{uri.path}#{uri.query.try { |query| "?#{query}" }}"
  end

  def self.stubs(name : String, stubs : StubServer::Stubs, replace : Hash(String, String) = {} of String => String) : Nil
    entries = JSON.parse(File.read(File.join(RecordedChat::DIR, "#{name}.json"))).as_a
    groups = {} of {String, String} => Array(StubServer::Reply)
    entries.each do |entry|
      address = entry["uri"].as_s
      replace.each { |from, to| address = address.gsub(from, to) }
      uri = URI.parse(address)
      resource = uri.query ? "#{uri.path}?#{uri.query}" : uri.path
      headers = {} of String => String
      entry["headers"]?.try(&.as_h.each { |header, value| headers[header] = local_url(value.as_s, stubs.base) })
      entry["content_type"]?.try(&.as_s?).try { |type| headers["Content-Type"] = type }
      body = entry["body_base64"]?.try { |encoded| Base64.decode(encoded.as_s) } || entry["body"].as_s
      replies = groups[{entry["method"].as_s.upcase, resource}] ||= [] of StubServer::Reply
      replies << StubServer::Reply.new(entry["status"].as_i, body, headers)
    end
    exhausted = StubServer.reply("#{name} records no further request", status: 501, content_type: "text/plain")
    groups.each { |(method, resource), replies| stubs.in_turn(method, resource, replies + [exhausted]) }
  end

  # Runs a server that replays cassette *name*, and yields a Context whose
  # *providers* talk to it, with the requests received.
  def self.with(name : String, *providers : String, & : CrystalLLM::Context, Array(TransportSpec::Request) ->) : Nil
    StubServer.run do |server|
      stubs(name, server)
      context = CrystalLLM.context do |config|
        providers.each { |provider| StubServer.configure(provider, server.base, config) }
      end
      yield context, server.requests
    end
  end
end
