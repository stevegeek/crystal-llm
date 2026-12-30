# Crystal-only: runs a command in a process group of its own, so that the
# command and every helper it started stop together (ruby_llm:
# `Open3.popen2(..., unsetenv_others: true, pgroup: true)`, and
# `Process.kill("KILL", -pid)`). Crystal's `Process.new` has no hook between
# fork and exec, so this forks through the standard library's own
# `fork_for_exec` (see mxc/spawn.cr) and runs, in the child, only system
# calls on memory prepared before the fork.
require "file_utils"
require "../mxc/spawn"

module CrystalLLM
  module Support
    # :nodoc:
    class ProcessGroup
      lib LibGroup
        fun setpgid(pid : LibC::PidT, pgid : LibC::PidT) : LibC::Int
      end

      # The leader's process id, which names the group.
      getter pid : LibC::PidT
      # Where to write what the command reads.
      getter input : IO::FileDescriptor
      # Where to read what the command writes.
      getter output : IO::FileDescriptor

      # Starts *command*, looked up on the PATH, with *env* as its whole
      # environment, in *directory*, its standard error discarded. Yields the
      # group, then stops it and everything in it, and returns the block's
      # value. Raises File::NotFoundError for a command that is not there.
      def self.open(command : Array(String), *, env : Hash(String, String), directory : String,
                    & : ProcessGroup -> T) : T forall T
        group = new(command, env, directory)
        begin
          yield group
        ensure
          group.stop
          group.close
        end
      end

      # Yields a new directory only this user can read, and removes it.
      def self.in_directory(prefix : String, & : String -> T) : T forall T
        path = File.tempname(prefix, "")
        Dir.mkdir(path, 0o700)
        begin
          yield path
        ensure
          FileUtils.rm_rf(path)
        end
      end

      def initialize(command : Array(String), env : Hash(String, String), directory : String)
        program = Process.find_executable(command.first)
        raise File::NotFoundError.new("Error executing process", file: command.first) unless program

        child_input, @input = IO.pipe(read_blocking: true)
        @output, child_output = IO.pipe(write_blocking: true)
        @pid = begin
          start(File.expand_path(program), command, env, directory, child_input, child_output)
        rescue error
          @input.close
          @output.close
          raise error
        ensure
          child_input.close
          child_output.close
        end
        @process = Process.new(Crystal::System::Process.new(@pid))
      end

      # Kills the whole group. The leader may already have exited while its
      # helpers still hold the group, and a group that is gone is left be.
      def stop : Nil
        LibC.kill(-@pid, LibC::SIGKILL)
      end

      # Closes the pipes and waits for the leader, once it was stopped.
      def close : Nil
        {@input, @output}.each do |io|
          io.close
        rescue IO::Error
          nil
        end
        @process.wait
      end

      private def start(program : String, command : Array(String), env : Hash(String, String), directory : String,
                        child_input : IO::FileDescriptor, child_output : IO::FileDescriptor) : LibC::PidT
        null = File.open(File::NULL, "w")
        report_r, report_w = IO.pipe(read_blocking: true)
        argv = pointers(command)
        envp = pointers(env.map { |name, value| "#{name}=#{value}" })
        path = program.check_no_null_byte.to_unsafe
        chdir = directory.check_no_null_byte.to_unsafe
        input_fd, output_fd, null_fd, report_fd = child_input.fd, child_output.fd, null.fd, report_w.fd

        pid = Crystal::System::Process.crystal_llm_fork_for_exec
        unless pid
          # The child: only system calls from here to exec.
          if LibC.dup2(input_fd, 0) >= 0 && LibC.dup2(output_fd, 1) >= 0 && LibC.dup2(null_fd, 2) >= 0 &&
             LibGroup.setpgid(0, 0) == 0 && LibC.chdir(chdir) == 0
            LibC.execve(path, argv, envp)
          end
          errno = Errno.value.value
          LibC.write(report_fd, pointerof(errno), 4)
          LibC._exit(127)
        end

        report_w.close
        failure = report_r.gets_to_end.to_slice
        report_r.close
        null.close
        return pid if failure.size < 4

        Process.new(Crystal::System::Process.new(pid)).wait
        raise File::Error.from_os_error("Error executing process", Errno.new(failure.to_unsafe.as(Int32*).value),
          file: command.first)
      end

      # A null-terminated array of C strings.
      private def pointers(values : Array(String)) : UInt8**
        list = Pointer(UInt8*).malloc(values.size + 1)
        values.each_with_index { |value, index| list[index] = value.check_no_null_byte.to_unsafe }
        list[values.size] = Pointer(UInt8).null
        list
      end
    end
  end
end
