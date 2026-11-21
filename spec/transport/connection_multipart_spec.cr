# Crystal-only: multipart and JSON request bodies of Transport::Connection.

require "../spec_helper"
require "../support/transport_helpers"

# A payload that holds a file part goes out as `multipart/form-data`; any
# other payload goes out as JSON.
private alias Connection = CrystalLLM::Transport::Connection
private alias Multipart = CrystalLLM::Transport::Multipart

private def ok
  ->(context : HTTP::Server::Context, _count : Int32) { TransportSpec.json(context, 200, "{}") }
end

private def connection_to(base : String) : Connection
  config = TransportSpec.config("#{base}/v1")
  Connection.new(SpecTransportProvider.new(config), config)
end

# The parts of a multipart body, by field name.
private def parts(request : TransportSpec::Request) : Hash(String, {String, String?, String?})
  found = {} of String => {String, String?, String?}
  boundary = request.headers["Content-Type"].split("boundary=").last
  HTTP::FormData.parse(IO::Memory.new(request.body), boundary) do |part|
    found[part.name] = {part.body.gets_to_end, part.filename, part.headers["Content-Type"]?}
  end
  found
end

describe CrystalLLM::Transport::Connection do
  describe "request bodies" do
    it "sends a JSON value as JSON" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).post("embeddings", JSON.parse(%({"input":"Ruby"})))

        requests.first.headers["Content-Type"].should eq("application/json")
        requests.first.body.should eq(%({"input":"Ruby"}))
      end
    end

    it "sends a Hash of JSON values and anything that answers to_json as JSON" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).post("embeddings", {"input" => JSON::Any.new("Ruby")})
        connection_to(base).post("embeddings", {input: "Ruby", dimensions: 3})

        requests.map(&.body).should eq([%({"input":"Ruby"}), %({"input":"Ruby","dimensions":3})])
      end
    end

    it "sends a String as it is, as JSON unless another Content-Type was set" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).post("invoke", %({"already":"encoded"}))
        connection_to(base).post("upload", "raw bytes") do |request|
          request.headers["Content-Type"] = "application/octet-stream"
        end

        requests.map(&.body).should eq([%({"already":"encoded"}), "raw bytes"])
        requests.map(&.headers.["Content-Type"]).should eq(["application/json", "application/octet-stream"])
      end
    end

    it "sends no body and no Content-Type for a nil payload" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).post("cancel", nil)

        requests.first.body.should be_empty
        requests.first.headers["Content-Type"]?.should be_nil
      end
    end

    it "sends a form that holds a file part as multipart/form-data" do
      TransportSpec.with_server(ok) do |base, requests|
        form = Multipart::Form.new
        form["model"] = "gpt-transcribe"
        form["temperature"] = 0.2
        form["file"] = Multipart::FilePart.new(IO::Memory.new("RIFFFAKEWAVDATA"), "audio/wav", "speech.wav")
        connection_to(base).post("audio/transcriptions", form)

        requests.first.headers["Content-Type"].should start_with("multipart/form-data; boundary=")
        sent = parts(requests.first)
        sent["model"].should eq({"gpt-transcribe", nil, nil})
        sent["temperature"].should eq({"0.2", nil, nil})
        sent["file"].should eq({"RIFFFAKEWAVDATA", "speech.wav", "audio/wav"})
      end
    end

    it "names the parts of arrays and nested forms the way Faraday does" do
      TransportSpec.with_server(ok) do |base, requests|
        form = Multipart::Form.new
        form["image"] = %w[first second].map do |bytes|
          CrystalLLM::Transport::UploadIO.new(IO::Memory.new(bytes), "image/png", "#{bytes}.png").as(Multipart::Value)
        end
        form["options"] = {"size" => "1024x1024".as(Multipart::Value)}
        form["request"] = Multipart::ParamPart.new(%({"mode":"fast"}), "application/json")
        connection_to(base).post("images/edits", form)

        requests.first.body.scan(/; name="([^"]+)"/).map(&.[1]).should eq(["image[]", "image[]", "options[size]", "request"])
        mode = %({"mode":"fast"})
        parts(requests.first)["request"].should eq({mode, nil, "application/json"})
      end
    end

    it "sends a plain payload as a form when the Content-Type asks for multipart/form-data" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).post("videos", JSON.parse(%({"prompt":"a cat","seconds":4}))) do |request|
          request.headers["Content-Type"] = "multipart/form-data"
        end

        sent = parts(requests.first)
        sent["prompt"].first.should eq("a cat")
        sent["seconds"].first.should eq("4")
      end
    end

    it "sends a form without a part as JSON" do
      TransportSpec.with_server(ok) do |base, requests|
        form = Multipart::Form.new
        form["model"] = "m"
        form["n"] = 2
        connection_to(base).post("images/generations", form)

        requests.first.headers["Content-Type"].should eq("application/json")
        requests.first.body.should eq(%({"model":"m","n":2}))
      end
    end

    it "sends every upload part again when a multipart request is retried" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        count == 1 ? TransportSpec.json(context, 500, %({"error":{"message":"Internal server error"}})) : TransportSpec.json(context, 200, "{}")
      end
      TransportSpec.with_server(handler) do |base, requests|
        form = Multipart::Form.new
        form["image"] = %w[first second].map do |bytes|
          Multipart::FilePart.new(IO::Memory.new(bytes), "image/png", "#{bytes}.png").as(Multipart::Value)
        end
        connection_to(base).post("images/edits", form)

        requests.size.should eq(2)
        requests.last.body.should eq(requests.first.body)
        requests.last.body.should contain("first")
        requests.last.body.should contain("second")
      end
    end
  end

  describe CrystalLLM::Transport::Multipart::FilePart do
    it "reads a file by its path and names the part after it" do
      file = File.tempfile("crystal_llm_part", ".wav") { |io| io << "RIFF" }
      begin
        part = Multipart::FilePart.new(file.path, "audio/wav")

        part.original_filename.should eq(File.basename(file.path))
        String.new(part.read).should eq("RIFF")
        String.new(part.read).should eq("RIFF")
        part.io.close
      ensure
        file.delete
      end
    end

    it "names a part without a file name as Faraday does" do
      Multipart::FilePart.new(IO::Memory.new("x"), "text/plain").original_filename.should eq("local.path")
    end
  end

  describe CrystalLLM::Transport::Multipart do
    it "finds a part at any depth" do
      part = Multipart::ParamPart.new("{}", "application/json")
      nested = {"outer" => [{"inner" => part.as(Multipart::Value)}.as(Multipart::Value)].as(Multipart::Value)}

      Multipart.multipart?(nested).should be_true
      Multipart.multipart?({"a" => "b".as(Multipart::Value)}).should be_false
    end

    it "refuses to send a part as JSON" do
      expect_raises(ArgumentError, "cannot be sent as JSON") do
        Multipart.to_json_any(Multipart::ParamPart.new("{}", "application/json"))
      end
    end

    it "makes a boundary of its own each time" do
      Multipart.unique_boundary.should_not eq(Multipart.unique_boundary)
    end
  end
end
