# ported from lib/ruby_llm/code_execution/bridge.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class CodeExecution < Tool
    # Carries the tool calls of a sandboxed program to the chat as files:
    # the program writes each request into a directory of its own, and
    # finds the reply in one it can only read. Files work in every sandbox,
    # where Landlock refuses sockets on Linux before 7.1.
    #
    # The program is not trusted, so a request is opened without following
    # links or waiting on a pipe, and replies are never written where the
    # program could have placed a link.
    #
    # Divergences from ruby_llm: the requests are read in a fiber, which
    # `close` asks to end where ruby_llm kills its thread, and `Events` is
    # the Queue they arrive in. Crystal writes a String that is not valid
    # UTF-8 as JSON without complaint, so a reply is checked for one.
    #
    # :nodoc:
    class Bridge
      MAX_REQUEST = 1024 * 1024
      MAX_BATCH   = 1000
      INTERVAL    = 5.milliseconds
      OPEN_FLAGS  = Workspace::OPEN_FLAGS | LibC::O_NONBLOCK
      MALFORMED   = {"error" => JSON::Any.new("A tool call takes a name and named arguments, in at most 1 MB of JSON")}
      UNWRITABLE  = {"error" => JSON::Any.new("The tool's result cannot be written as JSON")}

      # The end of the name of a request the program finished writing, and
      # how many hexadecimal digits come before it.
      private SUFFIX    = ".json"
      private ID_LENGTH = 32

      # What the program gets for a call: "value", "error", or "stop".
      alias Reply = Hash(String, JSON::Any)

      # A call the program made.
      record Request, id : String, name : String, arguments : Hash(String, JSON::Any), bridge : Bridge do
        def reply(reply : Reply) : Nil
          bridge.reply(id, reply)
        end
      end

      # A line the program printed.
      record Line, text : String

      # The program ended with *result*.
      record Done, result : Sandbox::Result

      # The sandbox, or the reader of the requests, raised *error*.
      record Failed, error : Exception

      # A call finished, with its outcome or the error it raised.
      record Ran, call : ProgramCall, result : Chat::ToolOutcome?, error : Exception?

      alias Event = Request | Line | Done | Failed | Ran

      # What happens to a program, in order, from whichever fiber it happens
      # in. Adding an event never waits.
      class Events
        def initialize
          @events = Deque(Event).new
          @lock = Mutex.new
          @arrived = Channel(Nil).new(1)
        end

        def <<(event : Event) : self
          @lock.synchronize { @events << event }
          select
          when @arrived.send(nil)
          else
          end
          self
        end

        # Takes the next event, or returns nil when there is none.
        def shift? : Event?
          @lock.synchronize { @events.shift? }
        end

        # Takes the next event, waiting up to *wait* for one.
        def pop(wait : Time::Span) : Event?
          deadline = Time.instant + wait
          loop do
            if event = shift?
              return event
            end
            remaining = deadline - Time.instant
            return unless remaining.positive?

            select
            when @arrived.receive
            when timeout(remaining)
            end
          end
        end
      end

      getter requests : String
      getter replies : String

      def initialize(@requests : String, @replies : String, @events : Events)
        @seen = [] of String
        @closed = false
        @finished = Channel(Nil).new
        spawn do
          read_requests
        ensure
          @finished.close
        end
      end

      def reply(id : String, reply : Reply) : Nil
        path = File.join(replies, "#{id}.json")
        File.write("#{path}.new", json(reply))
        File.rename("#{path}.new", path)
      end

      def close : Nil
        @closed = true
        @finished.receive?
      end

      private def read_requests : Nil
        until @closed
          arrived.each { |name| receive(name) }
          sleep INTERVAL
        end
      rescue error : Exception
        @events << Failed.new(error)
      end

      # A name that cannot be deleted, such as a directory's, is read once.
      private def arrived : Array(String)
        names = [] of String
        Dir.each_child(requests) do |name|
          names << name if request?(name)
          break if names.size >= MAX_BATCH
        end
        fresh = names - @seen
        @seen = names
        fresh.sort_by { |name| {written_at(name), name} }
      end

      # The program names its files, so a name may hold any bytes.
      private def request?(name : String) : Bool
        name.bytesize == ID_LENGTH + SUFFIX.bytesize && name.ends_with?(SUFFIX) &&
          name.to_slice[0, ID_LENGTH].all?(&.unsafe_chr.ascii_number?(16))
      end

      private def written_at(name : String) : Time
        File.info(File.join(requests, name), follow_symlinks: false).modification_time
      rescue IO::Error
        Time::UNIX_EPOCH
      end

      private def receive(name : String) : Nil
        id = name.byte_slice(0, ID_LENGTH)
        if call = parse(read(File.join(requests, name)))
          @events << Request.new(id, call[0], call[1], self)
        else
          reply(id, MALFORMED)
        end
      end

      private def read(path : String) : String?
        descriptor = LibC.open(path, OPEN_FLAGS, 0o666)
        return if descriptor < 0

        file = IO::FileDescriptor.new(descriptor)
        begin
          return unless file.info.file?

          content = IO::Memory.new
          IO.copy(file, content, MAX_REQUEST + 1)
          content.to_s
        ensure
          file.close
        end
      rescue IO::Error
        nil
      ensure
        delete(path)
      end

      private def delete(path : String) : Nil
        File.delete(path)
      rescue IO::Error
        nil
      end

      private def parse(text : String?) : {String, Hash(String, JSON::Any)}?
        return if text.nil? || text.bytesize > MAX_REQUEST

        call = JSON.parse(text).as_h?
        name = call.try(&.["name"]?).try(&.as_s?)
        arguments = call.try(&.["arguments"]?).try(&.as_h?)
        {name, arguments} if name && arguments
      rescue JSON::ParseException | ArgumentError
        nil
      end

      private def json(reply : Reply) : String
        text = reply.to_json
        text.valid_encoding? ? text : UNWRITABLE.to_json
      rescue JSON::Error
        UNWRITABLE.to_json
      end
    end
  end
end
