# ported from lib/ruby_llm/code_execution/node_installation.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class CodeExecution < Tool
    # The Node.js the application's PATH finds, as code execution mounts
    # it: the installation read-only, wherever a version manager put it.
    # Asks *node* itself for its executable, since a version manager's
    # shim is a different program. A node that links a shared OpenSSL,
    # such as Homebrew's, refuses to start when it cannot read that
    # OpenSSL's configuration file, so the file is mounted too. A node
    # without a working process.report mounts only its installation.
    #
    # :nodoc:
    class NodeInstallation
      private DETAILS = <<-JS
        (function () {
          var libraries = [];
          try {
            libraries = process.report.getReport().sharedObjects.filter(function (path) {
              return /libcrypto/.test(path);
            });
          } catch (error) {}
          return JSON.stringify([process.execPath, process.version, libraries]);
        })()
        JS
      private OPENSSL_DIR = %(OPENSSLDIR: ")

      @@current : NodeInstallation?
      @details : {String, String, Array(String)}?
      @openssl_config : Array(String)?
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
        [prefix].compact + openssl_config
      end

      private def executable : String?
        details.try(&.[0])
      end

      private def openssl_config : Array(String)
        @openssl_config ||= (details.try(&.[2]) || [] of String)
          .compact_map { |library| openssl_config_of(library) }.uniq
      end

      # A library's text is searched as bytes: it is not valid UTF-8.
      private def openssl_config_of(library : String) : String?
        content = File.read(library)
        start = content.byte_index(OPENSSL_DIR)
        return unless start

        start += OPENSSL_DIR.bytesize
        finish = content.byte_index('"', start)
        return if finish.nil? || finish == start

        config = File.join(content.byte_slice(start, finish - start), "openssl.cnf")
        File.realpath(config) if File.file?(config)
      rescue IO::Error | ArgumentError
        nil
      end

      private def details : {String, String, Array(String)}?
        return @details if @details_read

        @details_read = true
        @details = begin
          output = IO::Memory.new
          status = Process.run(@node, ["-p", DETAILS], output: output, error: Process::Redirect::Close)
          parse_details(output.to_s) if status.success?
        rescue IO::Error | JSON::ParseException
          nil
        end
      end

      private def parse_details(output : String) : {String, String, Array(String)}?
        found = JSON.parse(output).as_a?
        path = found.try(&.[0]?).try(&.as_s?)
        version = found.try(&.[1]?).try(&.as_s?)
        return unless path && version

        {File.realpath(path), version, Support::JSONValue.strings(found.try(&.[2]?))}
      end
    end
  end
end
