# ported from lib/ruby_llm/support/deprecated_enumerable.rb @ ruby_llm 2.2.3
module CrystalLLM
  module Support
    # Keeps chats and agents Enumerable over their messages through CrystalLLM
    # 2.x. Their `each` is deprecated, and the Enumerable methods built on it
    # with it: iterate `messages` instead. CrystalLLM 3.0 removes them.
    #
    # Divergence: Crystal's `Enumerable` is generic, so the element type is a
    # type argument: `include Support::DeprecatedEnumerable(Message)`.
    #
    # :nodoc:
    module DeprecatedEnumerable(T)
      include Enumerable(T)
    end
  end
end
