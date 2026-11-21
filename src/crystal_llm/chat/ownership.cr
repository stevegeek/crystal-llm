# ported from lib/ruby_llm/chat/ownership.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Chat
    # Attributes every provider attempt a chat's operations make, including
    # the tools they run, the converters a render runs, and the callbacks
    # of a completion a batch delivers, to the owner set with
    # `Chat#with_owner`, through the same fiber storage `CrystalLLM.with_owner`
    # uses. A chat without an owner leaves the surrounding one in place.
    #
    # Divergence: ruby_llm prepends this module, which wraps each operation
    # with `define_method`. Here the operations of `Rescuable::OPERATIONS`,
    # `render`, and `add_completion` run inside `owned { ... }`.
    #
    # :nodoc:
    module Ownership
      private def owned(& : -> T) : T forall T
        Accounting::Usage.owned_by(owner) { yield }
      end
    end
  end
end
