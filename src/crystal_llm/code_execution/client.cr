# ported from lib/ruby_llm/code_execution/client.rb @ ruby_llm 2.3.0
module CrystalLLM
  class CodeExecution < Tool
    # What a program loads before it starts, so it can call the chat's
    # tools as methods of `tools`. A call returns the tool's result or
    # raises ToolError. Told to stop, the program exits at once: it runs
    # again from the top later, so random numbers are seeded to repeat.
    #
    # Divergence from ruby_llm: the environment variables are
    # `CRYSTAL_LLM_TOOLS_*` and the Ruby module is CrystalLLMTools.
    #
    # :nodoc:
    module Client
      REQUESTS = "CRYSTAL_LLM_TOOLS_REQUESTS"
      REPLIES  = "CRYSTAL_LLM_TOOLS_REPLIES"
      SEED     = "CRYSTAL_LLM_TOOLS_SEED"

      RUBY = <<-'RUBY'
        require 'json'
        require 'securerandom'

        srand(ENV.fetch('CRYSTAL_LLM_TOOLS_SEED').to_i)

        class ToolError < StandardError; end

        module CrystalLLMTools
          class Result < Hash
            def [](key) = super(key.is_a?(Symbol) ? key.to_s : key)
            def fetch(key, ...) = super(key.is_a?(Symbol) ? key.to_s : key, ...)
            def key?(key) = super(key.is_a?(Symbol) ? key.to_s : key)
            def dig(key, *rest) = rest.empty? || self[key].nil? ? self[key] : self[key].dig(*rest)
          end

          def self.call(name, arguments)
            reply = JSON.parse(exchange(JSON.generate('name' => name, 'arguments' => arguments)), object_class: Result)
            Process.exit!(75) if reply['stop']
            raise ToolError, reply['error'] if reply['error']

            reply['value']
          end

          def self.exchange(request)
            id = SecureRandom.hex(16)
            path = File.join(ENV.fetch('CRYSTAL_LLM_TOOLS_REQUESTS'), id)
            File.write(path, request)
            File.rename(path, "#{path}.json")
            answer = File.join(ENV.fetch('CRYSTAL_LLM_TOOLS_REPLIES'), "#{id}.json")
            pause = 0.002
            until File.exist?(answer)
              sleep pause
              pause = [pause * 1.5, 0.05].min
            end
            File.read(answer, encoding: 'UTF-8')
          end

          class Caller < BasicObject
            def method_missing(name, arguments = {}, **keywords)
              ::CrystalLLMTools.call(name.to_s, arguments.merge(keywords))
            end

            def respond_to_missing?(*) = true
          end
        end

        module Kernel
          private

          def tools = (@@crystal_llm_tools ||= CrystalLLMTools::Caller.new)
        end
        RUBY

      PYTHON = <<-'PYTHON'
        import builtins, json, os, random, runpy, sys, time, uuid

        random.seed(int(os.environ["CRYSTAL_LLM_TOOLS_SEED"]))

        class ToolError(Exception):
            pass

        def _exchange(request):
            id = uuid.uuid4().hex
            path = os.path.join(os.environ["CRYSTAL_LLM_TOOLS_REQUESTS"], id)
            with open(path, "w", encoding="utf-8") as file:
                file.write(request)
            os.rename(path, path + ".json")
            answer = os.path.join(os.environ["CRYSTAL_LLM_TOOLS_REPLIES"], id + ".json")
            pause = 0.002
            while not os.path.exists(answer):
                time.sleep(pause)
                pause = min(pause * 1.5, 0.05)
            with open(answer, encoding="utf-8") as file:
                return file.read()

        def _call(name, arguments):
            reply = json.loads(_exchange(json.dumps({"name": name, "arguments": arguments})))
            if reply.get("stop"):
                os._exit(75)
            if reply.get("error") is not None:
                raise ToolError(reply["error"])
            return reply.get("value")

        class _Tools:
            def __getattr__(self, name):
                if name.startswith("__"):
                    raise AttributeError(name)
                return lambda arguments=None, **keywords: _call(name, {**(arguments or {}), **keywords})

        builtins.tools = _Tools()
        builtins.ToolError = ToolError
        sys.argv = sys.argv[1:]
        sys.path[0] = os.path.dirname(sys.argv[0])
        runpy.run_path(sys.argv[0], run_name="__main__")
        PYTHON

      JAVASCRIPT = <<-'JAVASCRIPT'
        const { randomUUID } = require("crypto");
        const fs = require("fs");
        const path = require("path");

        let state = Number(process.env.CRYSTAL_LLM_TOOLS_SEED) >>> 0;
        Math.random = () => {
          state = (state + 0x6d2b79f5) >>> 0;
          let value = Math.imul(state ^ (state >>> 15), state | 1);
          value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
          return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
        };

        class ToolError extends Error {}

        const exchange = async (request) => {
          const id = randomUUID().replaceAll("-", "");
          const file = path.join(process.env.CRYSTAL_LLM_TOOLS_REQUESTS, id);
          fs.writeFileSync(file, request);
          fs.renameSync(file, `${file}.json`);
          const answer = path.join(process.env.CRYSTAL_LLM_TOOLS_REPLIES, `${id}.json`);
          for (let pause = 2; !fs.existsSync(answer); pause = Math.min(pause * 1.5, 50)) {
            await new Promise((resolve) => setTimeout(resolve, pause));
          }
          return fs.readFileSync(answer, "utf8");
        };

        const call = async (name, args) => {
          const reply = JSON.parse(await exchange(JSON.stringify({ name, arguments: args })));
          if (reply.stop) process.reallyExit(75);
          if (reply.error != null) throw new ToolError(reply.error);
          return reply.value;
        };

        globalThis.ToolError = ToolError;
        globalThis.tools = new Proxy({}, {
          get: (_, name) => (typeof name === "string" && name !== "then" ? (args = {}) => call(name, args) : undefined),
        });
        JAVASCRIPT

      # The client of each language: its file name, its source, and the
      # arguments that load it before the script.
      FILES = {
        "ruby"       => {"client.rb", RUBY, %w[-r]},
        "python"     => {"client.py", PYTHON, [] of String},
        "javascript" => {"client.js", JAVASCRIPT, %w[--require]},
      }

      EXAMPLES = {
        "ruby"       => "tools.name(key: value) in Ruby",
        "python"     => "tools.name(key=value) in Python",
        "javascript" => "await tools.name({ key: value }) in JavaScript, inside an async function",
      }

      def self.languages : Array(String)
        FILES.keys
      end

      # Writes the client for *language* into *directory* and returns the
      # command that runs *script* with it.
      def self.command(language : Language, script : String, directory : String) : Array(String)
        filename, source, flags = FILES[language.name]
        path = File.join(directory, filename)
        File.write(path, source)
        [language.program] + flags + [path, script]
      end

      def self.env(bridge : Bridge, seed : UInt32) : Hash(String, String)
        {REQUESTS => bridge.requests, REPLIES => bridge.replies, SEED => seed.to_s, "PYTHONHASHSEED" => "0"}
      end
    end
  end
end
