# lib/ruby_llm/support/rescuable.rb @ ruby_llm 2.2.3 -- NOT PORTED YET.
#
# TODO(2.0 port): needs Agent / Tool / MCP — ruby_llm's `Support::Rescuable` is
# the `rescue_from` macro those three classes share. `rescue_from(*exception
# classes or class names, with: :method_name)` or `rescue_from(...) { |error| }`
# appends handlers to a per-class list; `rescue_handler_for(exception, within:)`
# searches that list in reverse declaration order, then each superclass up to
# `within`; `rescue_handlers?` reports whether the class or an ancestor declared
# any; and the instance method `rescue_with_handler(exception)` runs the matching
# handler on the instance (a named method is called with the exception, or with
# no arguments when it takes none; a block is `instance_exec`ed with the
# exception) and returns its value, re-raising when no handler matches.
#
# Everything about it is runtime metaprogramming (handlers keyed by class name
# strings resolved with `const_get`, `instance_exec`, `method(...).arity`), so
# the Crystal shape has to be a compile-time macro designed together with its
# first consumer. Port it with Agent / Tool.
