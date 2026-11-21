# ported from lib/ruby_llm/sandbox/landlock.rb @ ruby_llm 2.2.3
module CrystalLLM
  module Sandbox
    # Rewrites a policy for Landlock, which grants whole directory trees and
    # cannot take part of one away. Each readable or writable path that holds
    # a denied one is replaced by the entries around it, down to the denied
    # path, so the policy hides the same paths without denying anything
    # inside a granted tree. Entries added later to a directory granted entry
    # by entry stay hidden. A writable path cannot be split that way, since
    # creating files needs the directory itself, so a denied path inside one
    # raises ConfigurationError. Paths compare by where they really lead,
    # since that is what Landlock grants.
    #
    # :nodoc:
    module Landlock
      def self.policy(sandbox : CrystalLLM::MXC::Sandbox) : CrystalLLM::MXC::Sandbox
        denied, readable, writable = {sandbox.denied, sandbox.readable, sandbox.writable}.map do |paths|
          paths.map { |path| real(path) }
        end
        refuse_writable(writable, denied)
        sandbox.dup
          .with_readable(nil).with_readable(around(readable, denied))
          .with_writable(nil).with_writable(around(writable, denied))
          .with_denied(nil)
          .with_denied(denied.reject { |path| (readable + writable).any? { |root| inside?(path, root) } })
          .with_backend(:landlock)
      end

      def self.refuse_writable(writable : Array(String), denied : Array(String)) : Nil
        writable.each do |path|
          hidden = denied.find { |candidate| candidate != path && inside?(candidate, path) }
          next unless hidden

          raise ConfigurationError.new("Landlock cannot hide #{hidden} inside the writable #{path}. " \
                                       "Leave it out of the writable path, or run on Bubblewrap")
        end
      end

      def self.around(paths : Array(String), denied : Array(String)) : Array(String)
        paths.flat_map { |path| entries(path, denied) }.uniq
      end

      def self.entries(path : String, denied : Array(String)) : Array(String)
        return [] of String if hidden?(path, denied)
        return [path] if denied.none? { |hidden| inside?(hidden, path) }
        return [] of String unless Dir.exists?(path)

        Dir.children(path).sort.flat_map { |child| entries(File.join(path, child), denied) }
      end

      def self.hidden?(path : String, denied : Array(String)) : Bool
        denied.any? { |hidden| inside?(path, hidden) } || reaches?(path, denied)
      end

      def self.reaches?(path : String, denied : Array(String)) : Bool
        return false unless File.symlink?(path)

        target = File.realpath(path)
        denied.any? { |hidden| inside?(target, hidden) || inside?(hidden, target) }
      rescue File::Error
        true
      end

      def self.real(path : String) : String
        path = File.expand_path(path, home: true)
        begin
          File.realpath(path)
        rescue File::Error
          File.join(real(File.dirname(path)), File.basename(path))
        end
      end

      def self.inside?(path : String, root : String) : Bool
        path == root || path.starts_with?(File.join(root, ""))
      end
    end
  end
end
