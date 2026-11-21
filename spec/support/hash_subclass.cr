# Crystal-only: a Hash subclass, declared before the shard so the whole
# suite compiles as a program that has one does (Marten declares
# `Marten::Routing::MatchParameters < Hash(String, Parameter::Types)`).
# With it every Hash type is virtual, and a Tuple holding a Hash built by
# inference no longer matches its declared type (see PORTING.md, "Compiler
# pitfalls"). spec/hash_subclass_spec.cr exercises the sites that were
# fixed for it.
class HashSubclassSpecParameters < Hash(String, String | Int64 | Nil)
end
