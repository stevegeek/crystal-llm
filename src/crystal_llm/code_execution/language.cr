# ported from lib/ruby_llm/code_execution/language.rb @ ruby_llm 2.2.3
module CrystalLLM
  class CodeExecution < Tool
    # A language code execution runs: its name, the label the model reads,
    # the file its source is written to, the program that runs it, and the
    # arguments that check the program starts.
    #
    # Divergence from ruby_llm: names are Strings (`"ruby"`), as Symbols as
    # data are everywhere in the port.
    #
    # :nodoc:
    record Language, name : String, label : String, filename : String, program : String, check : Array(String) do
      # Returns the language named *name*. Raises KeyError for another name.
      def self.[](name : String | Symbol) : Language
        ALL.fetch(name.to_s) { raise KeyError.new("Missing hash key: #{name.to_s.inspect}") }
      end

      def command(path : String) : Array(String)
        [program, path]
      end

      def check_command : Array(String)
        [program] + check
      end
    end

    struct Language
      ALL = {
        "ruby"       => Language.new("ruby", "Ruby", "main.rb", "ruby", ["-e", "exit"]),
        "python"     => Language.new("python", "Python", "main.py", "python3", ["-c", "pass"]),
        "javascript" => Language.new("javascript", "JavaScript", "main.js", "node", ["-e", "0"]),
        "shell"      => Language.new("shell", "shell", "main.sh", "sh", ["-c", "exit 0"]),
      }
    end
  end
end
