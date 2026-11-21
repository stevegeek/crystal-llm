# Crystal-only: the counterpart of lib/mxc/chunk.rb in the mxc gem 0.4.1.
module CrystalLLM
  module MXC
    # A piece of output from a running sandbox, as passed to the block of
    # `Sandbox#run`.
    #
    #     sandbox.run("python3 build.py") { |chunk| print chunk.content }
    class Chunk
      # Returns the stream the output came from: "stdout" or "stderr".
      getter stream : String

      # Returns the output, as the bytes arrived: a String that need not be
      # valid UTF-8.
      getter content : String

      def initialize(*, stream : String | Symbol, @content : String)
        @stream = stream.to_s
      end

      # Returns true when the chunk came from standard output.
      def stdout? : Bool
        stream == "stdout"
      end

      # Returns true when the chunk came from standard error.
      def stderr? : Bool
        stream == "stderr"
      end

      def inspect(io : IO) : Nil
        io << "#<CrystalLLM::MXC::Chunk stream=" << stream.inspect << " content=" << content.inspect << '>'
      end
    end
  end
end
