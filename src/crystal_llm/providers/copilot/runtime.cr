# ported from lib/ruby_llm/providers/copilot/runtime.rb @ ruby_llm 2.3.0
#
# Divergences from ruby_llm: the CLI runs in a `Support::ProcessGroup`
# (ruby_llm: Open3), the watchdog is a fiber, so a callback that never yields
# to the scheduler is timed out when it returns, and a `request_timeout` of 0
# (it cannot be nil) runs without a deadline.
require "json"
require "../../protocols/copilot/exchange"
require "../../support/process_group"

module CrystalLLM
  module Providers
    class Copilot < Provider
      # One isolated CLI per step. Only the session.create frame contains the token.
      #
      # :nodoc:
      class Runtime
        COMMAND = %w[copilot --headless --stdio --no-auto-login --no-auto-update --log-level none]

        @callback_error : Exception? = nil
        @expires_at : Time::Instant? = nil

        def initialize(@config : Configuration)
        end

        def call(payload : Protocol::Payload, &block : String ->) : Hash(String, JSON::Any)
          token = @config.copilot_token.to_s
          Support::ProcessGroup.in_directory("crystal-llm-copilot-") do |dir|
            open(dir) do |input, output, stop|
              watch(stop) do
                exchange(input, output).call(dir, token, payload) do |text|
                  check_deadline
                  relay(block, text)
                  check_deadline
                end
              end
            end
          end
        rescue error : IO::Error
          raise error if error.same?(@callback_error)
          raise ConfigurationError.new("Install the standalone GitHub Copilot CLI") if error.is_a?(File::NotFoundError)

          raise ConnectionError.new("Copilot disconnected", cause: error)
        end

        # Starts the CLI and yields its pipes and what stops it. A seam for
        # specs, as are `exchange` and `now`.
        protected def open(dir : String, &block : IO, IO, Proc(Nil) -> Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          env = {"HOME" => dir, "TMPDIR" => dir, "PATH" => ENV["PATH"], "COPILOT_HOME" => dir}
          Support::ProcessGroup.open(COMMAND, env: env, directory: dir) do |group|
            block.call(group.input, group.output, -> { group.stop })
          end
        end

        protected def exchange(input : IO, output : IO) : Protocols::Copilot::Exchange
          Protocols::Copilot::Exchange.new(input, output)
        end

        protected def now : Time::Instant
          Time.instant
        end

        private def relay(block : String ->, text : String) : Nil
          block.call(text)
        rescue error
          @callback_error = error
          raise error
        end

        private def watch(stop : ->, & : -> T) : T forall T
          limit = @config.request_timeout.seconds
          return yield unless limit.positive?

          @expires_at = now + limit
          finished = Channel(Nil).new
          spawn(name: "crystal_llm-copilot-deadline") do
            select
            when finished.receive?
            when timeout(limit)
              stop.call
            end
          end
          begin
            result = yield
            check_deadline
            result
          rescue error : Error | IO::Error | RuntimeError
            check_deadline unless error.same?(@callback_error)
            raise error
          ensure
            finished.close
          end
        end

        private def check_deadline : Nil
          expires_at = @expires_at
          return unless expires_at && now >= expires_at

          raise ConnectionError.new("Copilot timed out", cause: IO::TimeoutError.new("Copilot timed out"))
        end
      end
    end
  end
end
