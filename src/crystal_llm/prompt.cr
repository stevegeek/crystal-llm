# ported from lib/ruby_llm/prompt.rb @ ruby_llm 2.3.0
require "ecr"
require "./prompt/context"

module CrystalLLM
  # Renders prompt templates from the application's prompt directory and
  # the directories added to `Prompt.roots`.
  #
  #     instructions = CrystalLLM::Prompt.render("support/instructions", product_name: "BillingHub")
  #
  # A prompt is an ECR template named `<name>.txt.ecr` under a prompt root:
  # `app/prompts/support/instructions.txt.ecr` above. Keyword arguments
  # become local variables of the template, and `local_assigns` holds them
  # all. `<%= render "tone" %>` inserts the partial `_tone.txt.ecr` next to
  # the current prompt, and a name with a path, such as `"shared/safety"`,
  # is looked up in the roots (`shared/_safety.txt.ecr`). Tags ending in
  # `-%>` drop the line break after them.
  #
  # Divergences from ruby_llm, which reads ERB files at run time:
  #
  # - Templates are ECR, compiled into the program. `render` and
  #   `CrystalLLM.render_prompt` are macros, so a prompt or partial name is
  #   a String literal, and the template's Crystal code is type-checked
  #   with the program. A file that does not exist still raises
  #   PromptNotFoundError when it is rendered, as in ruby_llm.
  # - Roots are directories at compile time, relative to the directory the
  #   compiler runs in (the project root, the counterpart of ruby_llm's
  #   `Dir.pwd`) or absolute. ruby_llm's `Prompt.roots << path` is
  #   `Prompt::Roots << path` (or `Prompt::Roots.push`, or
  #   `Prompt.add_root`), a macro called at the top level of a file before
  #   the renders it serves. `Prompt.roots` itself is read-only: its `<<`
  #   and `push` are compile errors that point to `Prompt::Roots`, since a
  #   directory added while the program runs could hold no compiled
  #   template. `Prompt.roots.each` yields the roots, as in ruby_llm.
  # - A local the template does not declare is a compile error, not a
  #   NameError, so an optional local is read with `local_assigns[:name]?`
  #   or `local_assigns.fetch(:name, default)`.
  # - There are no Prompt instances (ruby_llm's `Prompt.new(name)`, `#path`,
  #   and `#render` are internal); `Prompt.path(name)` gives the path a name
  #   resolves to.
  class Prompt
    # The application's prompt directory, which comes first among the roots.
    ROOT = "app/prompts"

    # The roots added with `add_root`, in the order they were added.
    #
    # :nodoc:
    ADDED_ROOTS = [] of String

    # Every template a `render` resolved: `[name, path or "", first
    # candidate path]`. A template's context reads its entry by index.
    #
    # :nodoc:
    TEMPLATES = [] of Array(String)

    # The ordered directories searched for prompt files. The application's
    # directory is always first, so an application can override any prompt
    # a library ships by placing its own at the same relative path.
    # Libraries append their own directories, at the top level of a file:
    #
    #     CrystalLLM::Prompt::Roots << "lib/my_engine/prompts"
    #
    # Each directory is a String literal, relative to the directory the
    # compiler runs in or absolute.
    class Roots
      include Enumerable(String)

      # The roots of `Prompt.roots`.
      #
      # :nodoc:
      INSTANCE = new

      # :nodoc:
      def initialize
      end

      # Appends a prompt directory and returns `Prompt.roots`.
      macro <<(path)
        ::CrystalLLM::Prompt.add_root({{ path }})
        ::CrystalLLM::Prompt.roots
      end

      # Appends prompt directories and returns `Prompt.roots`.
      macro push(*paths)
        {% for path in paths %}
          ::CrystalLLM::Prompt.add_root({{ path }})
        {% end %}
        ::CrystalLLM::Prompt.roots
      end

      # Roots are added at compile time, through `Prompt::Roots << path`.
      def <<(path) : self
        {% raise "Prompt roots are added at compile time: call `CrystalLLM::Prompt::Roots << \"dir\"` at the top level of a file" %}
      end

      # :ditto:
      def push(*paths) : self
        {% raise "Prompt roots are added at compile time: call `CrystalLLM::Prompt::Roots.push \"dir\"` at the top level of a file" %}
      end

      # Yields each prompt directory in lookup order.
      def each(& : String ->) : Nil
        {% begin %}
          {{ [::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS }}.each { |root| yield root }
        {% end %}
      end

      # Returns the prompt directories in lookup order.
      def to_a : Array(String)
        {% begin %}
          {{ [::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS }}
        {% end %}
      end

      # :nodoc:
      def inspect(io : IO) : Nil
        to_a.inspect(io)
      end
    end

    # Appends a prompt directory to the roots, after the application's and
    # any added before, as `Prompt::Roots << path` does. A directory
    # already among the roots keeps its place, so files compiled into one
    # program can each add the root they need.
    #
    #     CrystalLLM::Prompt.add_root "lib/my_engine/prompts"
    macro add_root(path)
      {% raise "A prompt root is a String literal, got #{path}" unless path.is_a?(StringLiteral) %}
      {% ::CrystalLLM::Prompt::ADDED_ROOTS << path unless ::CrystalLLM::Prompt::ADDED_ROOTS.includes?(path) %}
    end

    # Returns the ordered prompt directories, as `Prompt::Roots`.
    def self.roots : Roots
      Roots::INSTANCE
    end

    # The application's prompt directory.
    def self.root : String
      ROOT
    end

    # Returns the path the prompt *name* resolves to: the first root that
    # has the file, or the application's path when none does.
    macro path(_prompt_name)
      {% filename = _prompt_name.ends_with?(".txt.ecr") ? _prompt_name : _prompt_name + ".txt.ecr" %}
      {% candidates = ([::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS).map { |root| root + "/" + filename } %}
      {{ candidates.find { |candidate| file_exists?(candidate) } || candidates.first }}
    end

    # Renders the prompt *name* with *locals* and returns the text. Raises
    # PromptNotFoundError when no root has the prompt file.
    macro render(_prompt_name, **locals)
      {% unless _prompt_name.is_a?(StringLiteral) || _prompt_name.is_a?(SymbolLiteral) %}
        {% raise "CrystalLLM::Prompt.render takes the prompt name as a String literal, got #{_prompt_name}" %}
      {% end %}
      {% name = _prompt_name.id.stringify %}
      {% filename = name.ends_with?(".txt.ecr") ? name : name + ".txt.ecr" %}
      {% candidates = ([::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS).map { |root| root + "/" + filename } %}
      {% ::CrystalLLM::Prompt::TEMPLATES << [name, candidates.find { |candidate| file_exists?(candidate) } || "", candidates.first] %}
      {% index = ::CrystalLLM::Prompt::TEMPLATES.size - 1 %}
      {% if locals.empty? %}
        ::CrystalLLMPromptContext(NamedTuple(), {{ index }}).new(NamedTuple.new).to_s
      {% else %}
        ::CrystalLLMPromptContext(typeof({{ locals }}), {{ index }}).new({{ locals }}).to_s
      {% end %}
    end
  end
end
