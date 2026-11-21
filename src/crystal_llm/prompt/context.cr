# ported from lib/ruby_llm/prompt/context.rb @ ruby_llm 2.2.3
#
# The object a prompt template is evaluated in. Locals become local
# variables of the template, and `render` inserts a partial.
#
# The class is declared at the top level so that a constant in a template
# resolves as it does in the application: `Chat` in a template is the
# application's, not `CrystalLLM::Chat`. ruby_llm declares its class with
# its full name for the same reason.
#
# *L* is the NamedTuple type of the locals and *N* the index of the
# template in `CrystalLLM::Prompt::TEMPLATES`.
#
# :nodoc:
class CrystalLLMPromptContext(L, N)
  # Returns the locals passed to the current prompt or partial. Use it to
  # read an optional local, or a local whose name is not a valid Crystal
  # variable name:
  #
  #     <% if local_assigns[:product_name]? %>
  getter local_assigns : L

  def initialize(@local_assigns : L)
  end

  # Renders a partial with locals. A bare name is looked up next to the
  # current prompt only. A name with a path is looked up in the prompt roots.
  #
  #     <%= render "tone" %>
  #     <%= render "shared/safety", product_name: product_name %>
  #     <%= render partial: "shared/safety", locals: {product_name: product_name} %>
  macro render(_partial_name = nil, **options)
    {% if _partial_name.nil? %}
      {% name = options[:partial] %}
      {% locals = options[:locals] %}
      {% locals = nil if locals.is_a?(NilLiteral) %}
    {% else %}
      {% name = _partial_name %}
      {% locals = options.empty? ? nil : options %}
    {% end %}
    {% unless name.is_a?(StringLiteral) || name.is_a?(SymbolLiteral) %}
      {% raise "render takes the partial name as a String literal, got #{name}" %}
    {% end %}
    {% name = name.id.stringify %}
    {% current = ::CrystalLLM::Prompt::TEMPLATES[@type.type_vars[1]][0] %}
    {% parts = current.split("/") %}
    {% directory = parts.size > 1 ? parts[0..-2].join("/") : "." %}
    {% partial = name.gsub(/(\A|\/)([^\/]+)\z/, "\\1_\\2") %}
    {% unless name.includes?("/") || directory == "." %}
      {% partial = directory + "/" + partial %}
    {% end %}
    {% filename = partial.ends_with?(".txt.ecr") ? partial : partial + ".txt.ecr" %}
    {% candidates = ([::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS).map { |root| root + "/" + filename } %}
    {% ::CrystalLLM::Prompt::TEMPLATES << [partial, candidates.find { |candidate| file_exists?(candidate) } || "", candidates.first] %}
    {% index = ::CrystalLLM::Prompt::TEMPLATES.size - 1 %}
    {% if locals %}
      ::CrystalLLMPromptContext(typeof({{ locals }}), {{ index }}).new({{ locals }})
    {% else %}
      ::CrystalLLMPromptContext(NamedTuple(), {{ index }}).new(NamedTuple.new)
    {% end %}
  end

  # Writes the rendered template to *io*.
  def to_s(io : IO) : Nil
    {% begin %}
      {% template = ::CrystalLLM::Prompt::TEMPLATES[@type.type_vars[1]] %}
      {% keywords = %w[abstract alias annotation as as? asm begin break case class def do else elsif end ensure enum extend false for fun if in include instance_sizeof is_a? lib macro module next nil nil? of offsetof out pointerof private protected require rescue responds_to? return select self sizeof struct super then true type typeof uninitialized union unless until verbatim when while with yield] %}
      {% for key in @type.type_vars[0].keys %}
        {% local = "#{key.id}" %}
        {% if local =~ /\A(?![\p{Lu}\p{Lt}0-9])[a-zA-Z0-9_\x{80}-\x{10FFFF}]+\z/ && !keywords.includes?(local) %}
          {{ key.id }} = @local_assigns[{{ key.symbolize }}]
        {% end %}
      {% end %}
      {% if template[1] != "" %}
        ECR.embed({{ template[1] }}, io)
      {% else %}
        raise ::CrystalLLM::PromptNotFoundError.new({{ "Prompt file not found: #{template[2].id}" }})
      {% end %}
    {% end %}
  end
end
