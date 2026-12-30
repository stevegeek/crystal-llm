# ported from lib/ruby_llm/protocols/acp/session.rb @ ruby_llm 2.3.0
#
# Divergences from ruby_llm:
# - The process runs in a `Support::ProcessGroup` (ruby_llm: Open3), and the
#   watchdog is a fiber, so a callback that never yields to the scheduler is
#   timed out when it returns.
# - A tool call leaves the exchange as a `Tools::Called` exception
#   (ruby_llm: `throw :tool_call`).
# - `Configuration#request_timeout` counts whole seconds and cannot be nil;
#   0 runs the agent without a deadline, as there.
require "json"
require "system/user"
require "../../support/process_group"
require "./tools"

module CrystalLLM
  module Protocols
    class ACP < Protocol
      # Handles only session events. No editor filesystem, terminal or
      # interactive authentication capabilities are offered to the agent.
      #
      # :nodoc:
      class Session
        LIMIT        = 8 * 1024 * 1024
        STOP_REASONS = %w[end_turn max_tokens max_turn_requests refusal]

        alias Frame = Hash(String, JSON::Any)

        @home : String
        @tools = Tools.new([] of JSON::Any)
        @group : Support::ProcessGroup? = nil
        @session : String? = nil
        @prompting = false
        @seq = 0
        @expires_at : Time::Instant? = nil
        @callback_error : Exception? = nil

        # The home directory of the user this process runs as.
        def self.user_home : String?
          System::User.find_by?(id: LibC.getuid.to_s).try(&.home_directory)
        end

        # *limit* is how many bytes the agent may write in one step.
        def initialize(@provider : Provider::ACPHost, @config : Configuration, *, limit : Int32 = LIMIT)
          @budget = limit
          home = @provider.acp_home
          unless home && home == Session.user_home && Dir.exists?(home)
            raise ConfigurationError.new("Run ACP as the profile owner in an isolated worker")
          end
          @home = home
        end

        # Runs one turn, yielding the answer's text as it arrives. Returns the
        # ToolCall the agent made, or why it stopped.
        def run(payload : Protocol::Payload, &block : String ->) : ToolCall | String
          relay = ->(text : String) do
            check_deadline
            begin
              block.call(text)
            rescue error
              @callback_error = error
              raise error
            end
            check_deadline
          end
          Support::ProcessGroup.in_directory("acp-") do |dir|
            @tools = Tools.new(payload["tools"].as_a)
            launch(dir) { exchange(dir, payload, relay) }
          end
        end

        private def launch(dir : String, & : -> T) : T forall T
          command = @provider.acp_command
          raise not_installed unless installed?(command.first)

          env = {"PATH" => ENV["PATH"], "HOME" => @home, "TMPDIR" => dir}
          begin
            Support::ProcessGroup.open(command, env: env, directory: dir) do |group|
              @group = group
              watch(group) { yield }
            end
          rescue error : IO::Error
            raise error if error.same?(@callback_error)

            check_deadline
            raise not_installed if error.is_a?(File::NotFoundError)

            raise ConnectionError.new("ACP agent disconnected", cause: error)
          end
        end

        # The agent is never interrupted mid-callback: the watchdog stops its
        # process group, and the closed pipe ends the exchange.
        private def watch(group : Support::ProcessGroup, & : -> T) : T forall T
          limit = @config.request_timeout.seconds
          return yield unless limit.positive?

          @expires_at = now + limit
          finished = Channel(Nil).new
          spawn(name: "crystal_llm-acp-deadline") do
            select
            when finished.receive?
            when timeout(limit)
              group.stop
            end
          end
          begin
            result = yield
            check_deadline
            result
          ensure
            finished.close
          end
        end

        private def check_deadline : Nil
          expires_at = @expires_at
          return unless expires_at && now >= expires_at

          raise ConnectionError.new("ACP agent timed out", cause: IO::TimeoutError.new("ACP agent timed out"))
        end

        # A seam for specs.
        protected def now : Time::Instant
          Time.instant
        end

        private def not_installed : ConfigurationError
          ConfigurationError.new("Install #{@provider.acp_command.first} to use #{provider_name}")
        end

        private def provider_name : String
          @provider.as(Provider).name
        end

        # Whether *program* is an executable at an absolute path, or in a
        # directory the PATH names absolutely.
        def installed?(program : String) : Bool
          return absolute?(program) && runnable?(program) if program.includes?('/')

          ENV["PATH"].split(Process::PATH_DELIMITER).any? do |path|
            absolute?(path) && runnable?(File.join(path, program))
          end
        end

        private def absolute?(path : String) : Bool
          Path[path].absolute?
        end

        private def runnable?(candidate : String) : Bool
          File::Info.executable?(candidate) && !Dir.exists?(candidate)
        end

        private def exchange(dir : String, payload : Protocol::Payload, block : String ->) : ToolCall | String
          hello = request("initialize", {protocolVersion: 1, clientCapabilities: {} of String => JSON::Any})
          raise Error.new("Unsupported ACP version") unless hello["protocolVersion"]? == 1

          session = request("session/new", {cwd: dir, mcpServers: @tools.servers(hello)})
          id = session["sessionId"]?.try(&.as_s?)
          raise Error.new("Missing ACP session") if id.nil? || id.empty?

          @session = id
          select_model(session, id, payload["model"].as_s)
          prompt = [{type: "text", text: payload["prompt"]}]
          begin
            @prompting = true
            reply = request("session/prompt", {sessionId: id, prompt: prompt}, block)
            reason = reply["stopReason"]?.try(&.as_s?)
            raise Error.new("ACP turn did not finish") unless reason && STOP_REASONS.includes?(reason)

            reason
          rescue called : Tools::Called
            called.tool_call
          end
        end

        private def select_model(session : Frame, id : String, model : String) : Nil
          return if model == "default"

          options = session["configOptions"]?.try(&.as_a?) || [] of JSON::Any
          option = options.find { |entry| Support::JSONValue.dig?(entry, "category") == "model" }
          if option
            request("session/set_config_option", {sessionId: id, configId: option["id"], value: model})
          else
            request("session/set_model", {sessionId: id, modelId: model})
          end
        end

        private def request(method : String, params, block : (String ->)? = nil) : Frame
          id = @seq += 1
          write({id: id, method: method, params: params})
          loop do
            frame = read_frame
            if frame.has_key?("method")
              handle_request(frame, block)
            elsif frame["id"]? == id
              return response(frame)
            else
              raise Error.new("Unexpected ACP response id")
            end
          end
        end

        private def write(frame : NamedTuple) : Nil
          write(Support::JSONValue.object(**frame))
        end

        private def write(frame : Frame) : Nil
          group = @group || raise IO::Error.new("The agent is not running")
          group.input.puts(frame.merge({"jsonrpc" => JSON::Any.new("2.0")}).to_json)
          group.input.flush
        end

        private def read_frame : Frame
          group = @group || raise IO::Error.new("The agent is not running")
          line = group.output.gets('\n', @budget + 1) || raise IO::EOFError.new
          @budget -= line.bytesize
          raise Error.new("ACP response too large") if @budget.negative?

          frame = JSON.parse(line).as_h? if line.valid_encoding?
          raise Error.new("Invalid ACP frame") unless frame && frame["jsonrpc"]? == "2.0"

          frame
        rescue JSON::ParseException
          raise Error.new("Invalid ACP frame")
        end

        private def respond(frame : Frame) : Nil
          id = frame["id"]
          params = frame["params"]?
          case frame["method"].as_s?
          when "mcp/message"
            write(@tools.reply(params, session: @session, prompting: @prompting).merge({"id" => id}))
          when "session/request_permission"
            if params && @prompting && Support::JSONValue.dig?(params, "sessionId") == @session
              @tools.capture(params)
            end
            write({id: id, result: {outcome: {outcome: "cancelled"}}})
          else
            write({id: id, error: {code: -32_601, message: "Method not supported"}})
          end
        end

        private def handle_request(frame : Frame, block : (String ->)?) : Nil
          return respond(frame) if frame.has_key?("id")
          return unless block && frame["method"] == "session/update"
          return unless Support::JSONValue.dig?(frame, "params", "sessionId") == @session

          update = Support::JSONValue.dig?(frame, "params", "update")
          return unless Support::JSONValue.dig?(update, "sessionUpdate") == "agent_message_chunk"
          return unless Support::JSONValue.dig?(update, "content", "type") == "text"

          text = Support::JSONValue.dig?(update, "content", "text").try(&.as_s?)
          raise Error.new("Invalid ACP text") unless text

          block.call(text)
        end

        private def response(frame : Frame) : Frame
          if Support::JSONValue.dig?(frame, "error", "code") == -32_000
            raise UnauthorizedError.new("Sign in to #{provider_name} in its own application")
          end

          result = frame["result"]?.try(&.as_h?)
          return result if result && !frame.has_key?("error")

          raise Error.new("ACP agent rejected the request")
        end
      end
    end
  end
end
