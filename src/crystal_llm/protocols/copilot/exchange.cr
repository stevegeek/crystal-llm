# ported from lib/ruby_llm/protocols/copilot/exchange.rb @ ruby_llm 2.3.0
require "json"
require "./session"

module CrystalLLM
  module Protocols
    class Copilot < Protocol
      # One version 4 JSON-RPC conversation with the CLI.
      #
      # :nodoc:
      class Exchange
        MAX_BYTES = 4 * 1024 * 1024

        # A frame's header, "Content-Length: 1234", up to this many bytes.
        HEADER_BYTES = 128

        alias Frame = Hash(String, JSON::Any)

        # *budget* is how many bytes the CLI may write in the conversation,
        # and *session_id* the id its session gets.
        def initialize(@input : IO, @output : IO, *, @budget : Int32 = MAX_BYTES, @session_id : String = UUID.random.to_s)
        end

        def call(dir : String, token : String, payload : Protocol::Payload, &block : String ->) : Frame
          unless request(1, "connect", {} of String => JSON::Any)["protocolVersion"]? == 4
            raise ConfigurationError.new("Copilot CLI must support protocol version 4")
          end

          session = Session.new(payload, @session_id)
          created = request(2, "session.create", session.settings(dir, token, payload))
          raise Error.new("Unexpected Copilot session") unless created["sessionId"]? == session.id

          request(3, "session.options.update", session.options)
          send_frame(4, "session.send", {sessionId: session.id, prompt: payload["transcript"]})
          loop do
            frame = read_frame
            if frame["method"]? == "session.event"
              outcome = session.receive(frame["params"], &block)
              return outcome if outcome
            elsif frame.has_key?("id")
              result(frame, 4)
            end
          end
        end

        private def request(id : Int32, method : String, params) : Frame
          send_frame(id, method, params)
          loop do
            frame = read_frame
            return result(frame, id) if frame.has_key?("id")
          end
        end

        private def result(frame : Frame, id : Int32) : Frame
          result = frame["result"]?.try(&.as_h?)
          return result if frame["id"]? == id && result && !frame.has_key?("error")

          raise Error.new("Copilot rejected the request")
        end

        private def send_frame(id : Int32, method : String, params) : Nil
          body = {jsonrpc: "2.0", id: id, method: method, params: params}.to_json
          @input << "Content-Length: " << body.bytesize << "\r\n\r\n" << body
          @input.flush
        end

        private def read_frame : Frame
          header = read_header
          size = header.match(/\AContent-Length: (\d+)\r\n\r\n\z/).try(&.[1].to_i64?) || 0_i64
          raise Error.new("Invalid Copilot frame size") if size.zero?
          if size + header.bytesize > @budget
            raise Error.new("Copilot exceeded the 4 MiB response limit for this step")
          end
          @budget -= size.to_i32 + header.bytesize

          body = Bytes.new(size)
          raise Error.new("Invalid Copilot frame") unless @output.read_fully?(body)

          text = String.new(body)
          frame = JSON.parse(text).as_h? if text.valid_encoding?
          raise Error.new("Invalid Copilot frame") unless frame && frame["jsonrpc"]? == "2.0"

          frame
        rescue JSON::ParseException
          raise Error.new("Invalid Copilot frame")
        end

        # Reads up to and including the blank line that ends a header, or as
        # much of it as a header may take.
        private def read_header : String
          header = IO::Memory.new
          while header.size < HEADER_BYTES && (byte = @output.read_byte)
            header.write_byte(byte)
            break if byte === '\n' && header.to_slice[-4..]? == "\r\n\r\n".to_slice
          end
          raise IO::EOFError.new if header.empty?

          header.to_s.scrub
        end
      end
    end
  end
end
