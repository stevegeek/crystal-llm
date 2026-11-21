# ported from lib/ruby_llm/code_execution/node_installation.rb @ ruby_llm 2.2.3
module CrystalLLM
  class CodeExecution < Tool
    # The Node.js the application's PATH finds, as code execution mounts
    # it: the installation read-only, wherever a version manager put it.
    # Asks *node* itself for its executable, since a version manager's
    # shim is a different program.
    #
    # :nodoc:
    class NodeInstallation
      @@current : NodeInstallation?
      @details : {String, String}?
      @details_read = false

      def self.current : NodeInstallation
        @@current ||= new
      end

      def initialize(*, @node : String = "node")
      end

      def prefix : String?
        executable.try { |path| File.dirname(File.dirname(path)) }
      end

      def bin_dir : String?
        executable.try { |path| File.dirname(path) }
      end

      def version : String?
        details.try(&.[1])
      end

      def readable : Array(String)
        [prefix].compact
      end

      private def executable : String?
        details.try(&.[0])
      end

      private def details : {String, String}?
        return @details if @details_read

        @details_read = true
        @details = begin
          output = IO::Memory.new
          status = Process.run(@node, ["-p", %(process.execPath + "\\n" + process.version)],
            output: output, error: IO::Memory.new)
          lines = output.to_s.lines
          status.success? && lines.size == 2 ? {File.realpath(lines[0]), lines[1]} : nil
        rescue IO::Error
          nil
        end
      end
    end
  end
end
