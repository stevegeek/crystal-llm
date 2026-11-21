# ported from lib/ruby_llm/prompt.rb @ ruby_llm 2.2.3
require "ecr"
require "./prompt/context"

module CrystalLLM
  # Renders prompt templates from the application's prompt directory and
  # the directories added with `Prompt.add_root`.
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
  #   `Dir.pwd`) or absolute. ruby_llm's `Prompt.roots << path` is the
  #   `Prompt.add_root(path)` macro, called at the top level of a file.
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

    # Appends a prompt directory to the roots, after the application's and
    # any added before. An application can override a prompt a library
    # ships by placing its own at the same relative path.
    #
    #     CrystalLLM::Prompt.add_root "lib/my_engine/prompts"
    macro add_root(path)
      {% ::CrystalLLM::Prompt::ADDED_ROOTS << path %}
    end

    # Returns the prompt directories in lookup order.
    def self.roots : Array(String)
      {% begin %}
        [ROOT] + {{ ::CrystalLLM::Prompt::ADDED_ROOTS.empty? ? "[] of String".id : ::CrystalLLM::Prompt::ADDED_ROOTS }}
      {% end %}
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
