# Porting CrystalLLM from ruby_llm

CrystalLLM is a **faithful, version-tracking port** of [ruby_llm](https://github.com/crmne/ruby_llm)
(by Carmine Paolino). It keeps ruby_llm's public API, names, and file layout, so
ruby_llm's documentation reads for CrystalLLM after a mechanical
`RubyLLM -> CrystalLLM` swap plus type annotations. This document is the
reference for contributors who port the next upstream release: how the port is
organized, the conventions that turn Ruby into Crystal, and, per area, where the
Crystal code differs from upstream and why.

## Upstream reference and versioning

- **Upstream reference: ruby_llm v2.3.0.** Every ported file says so in its
  header (see "Header convention" below).
- **The version tracks upstream.** CrystalLLM `X.Y.Z` has the public surface of
  ruby_llm `X.Y.Z`; the current version is **2.3.0** (`shard.yml` and
  `CrystalLLM::VERSION` in `src/crystal_llm/version.cr`). The version moves only
  when the port of the matching upstream release is complete.
- Everything in upstream's `lib/` is ported except the Rails layer
  (`lib/ruby_llm/active_record/**`, `lib/ruby_llm/railtie.rb`,
  `lib/generators/**`, `lib/tasks/**`); see "Known differences".

## Known differences

What a ruby_llm user notices first. Each item links to the section that has the
details.

- **Types where Ruby is dynamic.** Option Hashes are `Hash(String, JSON::Any)`,
  Symbols used as data are Strings (`message.role == "assistant"`), and many
  mistakes ruby_llm raises for at run time (an unknown keyword option, a
  malformed declaration) are compile errors. See [Conventions](#conventions).
- **Tool parameters come from `execute`.** The argument names and types of
  `execute` are read while compiling; each JSON argument is converted to its
  type, and a value of the wrong type is an `Invalid tool arguments` result.
  Inferred parameters carry the JSON Schema type of the Crystal type (ruby_llm
  infers "string"). See [Tools](#tools-questions-and-schemas).
- **Schemas are in-tree.** `CrystalLLM::Schema` ports the schematist gem's DSL;
  there is no separate shard. See [Tools](#tools-questions-and-schemas).
- **Typed structured output** (Crystal-only): `chat.with_schema(T)` for a
  `JSON::Serializable` type and `chat.ask_as(message, T)`. See [Chat](#chat).
- **Prompts are compiled.** Templates are ECR (`<name>.txt.ecr`), rendered by
  macros that take a String literal; prompt roots are added at compile time
  (`Prompt::Roots << "path"`), and `Prompt.roots << path` does not compile. See
  [Chat](#chat) and [Agent](#agent).
- **Blocks run as methods.** Agent, Judge, and MCP declarations turn a block or
  `-> { }` literal into a method of the class, which is how ruby_llm's
  `instance_exec` is reproduced; a Proc held in a variable is called without the
  receiver. See [Agent](#agent), [Judge](#judge), [MCP](#mcp-and-tasks).
- **Fibers only.** Tool concurrency is `"fibers"` (`concurrency: true` means
  fibers; `"threads"` is an unknown mode). Crystal fibers do not inherit fiber
  storage: code that spawns fibers carries it with `Support::FiberStorage`. See
  [Conventions](#conventions) and [Chat](#chat).
- **No Faraday.** The middleware stack is ported on the standard library's
  `HTTP::Client`; there is no `faraday_adapter` option. Proxies honour
  `socks5://` and `socks5h://` (Faraday's net_http adapter does not), and
  `WebsocketConnection` honours `http_proxy` where ruby_llm raises. Without
  `http_proxy`, the environment's proxy variables apply, as with Faraday. TLS
  versions are 1.2 and 1.3 only; `log_regexp_timeout` is advisory. See
  [Transport](#transport).
- **Google credentials in-tree.** Vertex AI reads service account keys, gcloud
  user credentials, workload identity federation configurations whose subject
  token comes from a file or a URL, and the metadata server, in googleauth's
  order. Federation from AWS credentials or an executable, and
  `impersonated_service_account` files, raise ConfigurationError. See
  [Providers](#providers-and-protocols).
- **Sandboxes are Linux only.** The mxc gem and MXC SDK are ported in-tree
  (`CrystalLLM::MXC`, Bubblewrap and Landlock). Seatbelt (macOS) and process
  containers (Windows) are not ported, so elsewhere every sandbox reports itself
  unsupported. On Landlock every network is refused, as with mxc, so package
  installs need Bubblewrap. `MXC.spawn` (interactive runs) is not ported and
  `Result#cpu_time` is always nil. See [Sandbox](#sandbox-and-mxc).
- **Code execution uses the Ruby on the PATH**, as it uses Node.js; without one,
  Ruby is left out of the tool. See [Code execution](#code-execution).
- **OpenTelemetry without a dependency.** The application adapts its tracing
  library by subclassing `OpenTelemetry::TracerProvider` and friends;
  `NoopTracerProvider` and `InMemoryTracerProvider` are ready. See
  [OpenTelemetry](#opentelemetry).
- **Evaluations.** Assertions are Minitest's names without Minitest, minus
  `assert_respond_to`, `assert_predicate`, `assert_operator`, `assert_send`,
  and `skip`. One spec integration (`crystal_llm/evaluation/spec`) stands for
  both the RSpec and the Minitest one. The `ruby_llm:eval` rake task is not
  ported. See [Evaluations](#evaluations).
- **MCP listeners** run in a fiber or, with `concurrency: false`, in the
  caller. A block given to `MCP#listen` cannot `break`; it closes the MCP to
  stop. See [MCP](#mcp-and-tasks).
- **Not ported**: the Rails layer (ActiveRecord `acts_as_*`, the Railtie, the
  generators, the rake tasks, Active Storage attachments, the file store's
  `DEFAULT_STORE` and `store_lambda:`); the Marten integration lives in the
  separate `crystal-llm-marten` shard. Also `ResearchJob::InterruptedError`
  (Crystal has no `Interrupt` exception) and `Support::Utils.safe_constantize`.
  See [Conventions](#conventions).
- **Renames.** Event names end in `.crystal_llm`, environment variables are
  `CRYSTAL_LLM_*`, the usage table is `crystal_llm_usage_entries`, the cache
  directory is `crystal_llm`, and names ruby_llm gives provider-side objects
  (batch files, job names, upload folders) say `crystal_llm`. See
  [Conventions](#conventions).
- **The test helper is opt-in.** `require "crystal_llm/test_helper"` installs a
  `Provider.interceptor`; it is not loaded by `require "crystal_llm"`. See
  [Test helper](#test-helper).

## Layout mapping

The layout follows upstream exactly, subdirectories and module nesting
included: `lib/ruby_llm/support/utils.rb` is `src/crystal_llm/support/utils.cr`,
`CrystalLLM::Support::Utils`.

| ruby_llm | CrystalLLM |
|---|---|
| `lib/ruby_llm.rb` | `src/crystal_llm.cr` |
| `lib/ruby_llm/<x>.rb` | `src/crystal_llm/<x>.cr` |
| `lib/ruby_llm/providers/<p>.rb` + `providers/<p>/**` | `src/crystal_llm/providers/<p>.cr` + `providers/<p>/**` |
| `lib/ruby_llm/protocols/<p>.rb` + `protocols/<p>/**` | `src/crystal_llm/protocols/<p>.cr` + `protocols/<p>/**` |
| `lib/ruby_llm/models.json`, `aliases.json` | `src/crystal_llm/models.json`, `aliases.json` (copied verbatim) |
| `lib/ruby_llm/evaluation/{rspec,minitest}.rb` | `src/crystal_llm/evaluation/spec.cr` |
| `spec/ruby_llm/<x>_spec.rb` | `spec/<x>_spec.cr` |
| `lib/ruby_llm/active_record/**`, `railtie.rb`, `lib/generators/**`, `lib/tasks/**` | not ported (see `crystal-llm-marten` for Marten) |

Crystal-only files say so in their header: helpers that stand in for a gem or a
Ruby library (`support/fiber_local.cr`, `support/json_value.cr`,
`support/process_group.cr`, `support/spell_checker.cr`, `transport/env.cr`, `transport/middleware.cr`,
`transport/proxy.cr`, `transport/environment_proxy.cr`, `transport/ssl_options.cr`, `open_telemetry/api.cr`,
`providers/vertexai/google_auth.cr`, `protocols/cohere/avro.cr`, `mxc.cr` +
`mxc/*`, `mcp/transport.cr`, ...), and declaration helpers Crystal needs
(`agent/declarations.cr`, `chat/typed_schema.cr`, `evaluation/returned.cr`).

## Porting the next upstream release

1. **Diff the tags.** In a clone of ruby_llm,
   `git diff v2.3.0..<new-tag> --stat -- lib spec` lists what changed. The 1:1
   layout keeps the rest mechanical: each changed `lib/ruby_llm/<x>.rb` maps to
   `src/crystal_llm/<x>.cr`, each changed `spec/ruby_llm/<x>_spec.rb` to
   `spec/<x>_spec.cr`.
2. **Port file by file**, source and specs together, following the conventions
   below and the section of the area the file belongs to. A new file is added to
   the requires of `src/crystal_llm.cr`; a deleted one is deleted here too.
3. **Update the header** of every file you bring up to the new release (see
   below). `grep -rLE '@ ruby_llm <new>|Crystal-only' src --include='*.cr'` and
   `grep -rLE '@ ruby_llm <new>|Crystal-only' spec --include='*_spec.cr'` then
   list the files left (`schema.cr` names the schematist release it ports).
4. **Re-copy the data files.** `models.json` and `aliases.json` are data, not
   code: copy them verbatim from the gem rather than re-deriving them.
5. **Bump the version** (`shard.yml`, `src/crystal_llm/version.cr`, and the
   reference above) once the whole release is ported.

### Header convention

- A source file starts with `# ported from lib/ruby_llm/<x>.rb @ ruby_llm <version>`.
- A spec file starts with `# ported from spec/ruby_llm/<x>_spec.rb @ ruby_llm <version>`;
  one that ports part of an upstream spec, or several, names them
  (`# ported from the Azure examples of spec/ruby_llm/protocols/files_spec.rb
  and ...`). The comment goes on with what differs from upstream, if anything.
- A file with no upstream counterpart starts with `# Crystal-only: <what it
  covers>` (for a source file: which gem or Ruby feature it stands in for).

### Running the specs

- `script/spec [files]` runs the suite with the toolchain `mise.toml` pins.
  Where the system allows unprivileged user namespaces it runs inside
  `unshare -rn`: a private network namespace with only a loopback interface, so
  no request can leave the machine, and a host application firewall that holds
  new connections until it decides cannot stall the specs' local servers. Set
  `CRYSTAL_LLM_SPEC_NETNS=0` to use the host's network. `script/shards` runs
  shards with the same toolchain.
- **Specs are offline.** Where ruby_llm's specs call live providers through VCR
  cassettes or stub requests with WebMock, the port runs a local server on
  127.0.0.1 and asserts on the request it received and on what was parsed from
  the reply. Each area's section names its spec helpers (`FakeLLM`,
  `TransportSpec`, `ChatSpec`, `FakeOps`, the per-provider `*Spec` modules).
- **Recorded responses.** `spec/support/recorded_chat.cr` (`RecordedChat`)
  serves the responses ruby_llm recorded in its VCR cassettes, one JSON file per
  upstream cassette under `spec/fixtures/cassettes/chat/`, so an upstream live
  example runs offline. `scripts/harvest_cassettes.cr` (a development tool, not
  part of the shard) mines the per-provider response bodies under
  `spec/fixtures/cassettes/<provider>/` that `spec/cassettes/*_real_spec.cr`
  parse.
- **The network guard.** `spec/spec_helper.cr` sets
  `CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK`; with it set, `Transport::Adapter` and
  `WebsocketConnection` refuse any host that is not local (proxy hosts
  included). The spec helper also resets global state before each example and
  never touches the user's cache directory.
- An example that needs what the host may lack (a sandbox backend; `ruby`,
  `node`, or `python3` on the PATH) is pending there, with the reason; one that
  would need the network (installing from a package registry) is pending
  always.
- `crystal build --no-codegen src/crystal_llm.cr` only checks code something
  calls, so the specs are what compile a protocol: call every operation and
  every hook.

## Conventions

These hold across the code base; the area sections below only note where an
area goes further.

- **Every `to_h` returns `Hash(String, JSON::Any)`** with String keys, and every
  constructor that reads registry or wire data takes the same shape, so
  `Model.new(model.to_h)` round-trips as in Ruby. Wire data travels as
  `JSON::Any`.
- **Symbols as data are Strings** (`"chat"`, `"succeeded"`, `"text_tokens"`,
  `"batch"`). Parameters that ruby_llm documents with symbols accept
  `String | Symbol`, so `model.supports?(:vision)` and `by_provider(:openai)` read
  the same.
- **Keyword-only arguments stay keyword-only** (`Tokens.new(input: 10)`,
  `Error.new("message", response: response)`).
- **An options-Hash constructor becomes keyword arguments plus a Hash overload**:
  `Message.new(role: :user, content: "Hi")` builds one, and `Message.new(hash)`
  reads the `Hash(String, JSON::Any)` that `to_h` returns. A value that reads
  wire data alone has `from_h` (`Citation.from_h`, `Attachment.from_h`).
- **Bytes travel as a String where ruby_llm uses a binary String**
  (`Attachment#content`, `DownloadedFile`): it holds the bytes as they are, which
  need not be valid UTF-8; `to_slice` gives them as `Bytes`.
- **A streamed tool call keeps its argument text apart**: `ToolCall#arguments` is
  always a Hash, and the text still arriving is `ToolCall#arguments_fragment`
  (`ToolCall.new(arguments: "{...")`, `append_arguments_fragment`).
- **Token counts are `Int64`**, prices and costs `Float64`.
- **Configuration options** are declared with the `option name : Type = default`
  macro (or `nilable_string_option name`, whose setter turns a blank String into
  nil as ruby_llm's option DSL does); provider files reopen `Configuration` and
  use the same macros. Each assignment bumps `Configuration#revision`.
  `faraday_adapter` and `broadcast_messages` are not ported (Ruby and Rails
  only).
- **Duck-typed collaborators become small base types**: `Instrumenter`,
  `Models::Registry::Store`, `Accounting::Usage::Ledger`,
  `Accounting::Usage::Owner`, `Provider::CapabilityAugmenter`,
  `Message::Conversation`, `QueuedMessage::Queue`,
  `Attachment::ProviderFileStore`. Optional methods are detected with
  `responds_to?`.
- **Fiber storage** (`Fiber[key]` in Ruby) is `Support::FiberLocal(T)`. Crystal
  fibers do not inherit it: code that spawns fibers carries it across with
  `Support::FiberStorage.snapshot` / `.inherit`.
- **Errors raised at declaration become compile errors** where Crystal can tell
  while compiling: an unknown keyword option, a malformed `rescue_from`, a
  callback declared with both a method name and a block. The area sections name
  them.
- **Renames**: `.ruby_llm` event names end in `.crystal_llm`,
  `ruby_llm_usage_entries` is `crystal_llm_usage_entries`, `RUBYLLM_*` environment
  variables are `CRYSTAL_LLM_*`, and the cache directory is `crystal_llm`.
- **Equality.** Crystal's Hash and Set compare keys with `==` and `#hash`,
  which every value class defines as upstream. `StoredFile#eql?` and
  `Citation#eql?` exist as aliases of `==`, as ruby_llm's `alias eql? ==`.
- **Hash conversions.** `Transcription::Segment#to_hash` is `to_h`, as
  upstream. `ToolCall::Collection#as_json` returns the JSON-shaped
  `Hash(String, JSON::Any)` of each call's `to_h` by ID (what `to_json`
  writes); upstream returns Active Support's `as_json`, or `to_h` without it.
- **Visibility.** `Transport::JsonResponse#on_complete` is public, as
  Faraday's hook is upstream. `MCP::HTTP::Stream#headers` is a public getter;
  `MCP::HTTP#headers(message, version, session)` is private, as upstream.
- **`Support::Rescuable`**: ruby_llm's `rescue_handlers` list (searched at
  run time with `const_get` and `instance_exec`) is a `RESCUE_HANDLERS`
  constant each class builds while compiling, and `rescue_handlers?` answers
  whether there are any (see `support/rescuable.cr`).
- **Not ported, for want of a Crystal counterpart**:
  `Support::Utils.safe_constantize` and the other helpers that bridge Ruby's
  symbol and string keys (`deep_stringify_keys`, `deep_symbolize_keys`);
  `Attachment#active_storage?` and its helpers; `ResearchJob::InterruptedError`
  (Crystal has no `Interrupt` exception: a signal is delivered to a handler, not
  raised in the fiber that waits, so a blocking `research` cannot cancel its job
  when the process is interrupted; see `research_job.cr`).
- **Crystal-only helpers** that stand in for Ruby libraries:
  `support/spell_checker.cr` (`Support::SpellChecker`, Ruby's
  `DidYouMean::SpellChecker`, which suggests the tool a model meant; the
  standard library has only `Levenshtein.find`) and
  `protocols/cohere/avro.cr` (`Protocols::Cohere::Avro`, a reader of the Avro
  object container files Cohere stores batch results and datasets in, where
  ruby_llm uses the optional avro gem; null, deflate, and Snappy blocks).

### Compiler pitfalls

Crystal 1.21 behaviours the code base works around; keep to them in new
code.

- **A Hash subclass anywhere makes every Hash type virtual.** Once a
  program subclasses an instance of Hash (Marten declares
  `Marten::Routing::MatchParameters < Hash(String, Parameter::Types)`), a
  Tuple, NamedTuple, or Proc holding a Hash, built by inference (`map`,
  `compact_map`, `select`, `sort_by`, a literal), no longer matches the
  declared type it is returned as or assigned to: "must return
  Array(Tuple(Int64, Hash(String, JSON::Any))) but it is returning
  Array(Tuple(Int64, Hash(String, JSON::Any)))". Build such a collection as
  an explicitly typed Array with `<<` (`Model::PricingCategory.context_tiers_from_cost`).
  `spec/support/hash_subclass.cr`, which `spec/spec_helper.cr` requires
  before the shard, declares one so the whole suite compiles with Hash
  virtual. A Hash subclass declared *after* the shard is required trips a
  separate compiler error inside `Hash` itself (`@entries` of
  `Support::Instrumentation::Payload`), so require the library that
  declares one (Marten) first.
- **A module type stored nilable merges its includers.** See the Agent's
  record handle: keep module-typed values non-nilable and local, or go
  through procs built for the concrete class.
- **`super` inside a captured block.** A captured block (`&block : -> T`,
  as `Chat#running_agent` takes) cannot hold `yield`, and `super` inside one
  is unreliable. In a *module* method it resolves to the method itself (it
  recurses; for an overload it can pick the other one). In a method defined
  in the class body (`def ask_later(message, *, with attachments = nil);
  running_agent { super }; end`, over a module's or a parent class's
  `ask_later`) it compiles only while every call that reaches the method
  passes positional arguments alone: the first call anywhere in the program
  that passes a named one (`ask_later(message, with: files)`, from a module
  method such as `ask` or from anywhere else) fails with "undefined method
  'ask_later:with' for Object", whether the `super` is bare or spells out
  its arguments. Do not call `super` there: move the parent's body into a
  method of another name (`ask_later_body(message, attachments)`) that both
  the parent's `ask_later` and the wrapper call, or wrap the body where it
  is defined.

- **A class that has subclasses, as the type of a block's argument.** With
  `def with_chat(& : Chat ->)` and `yield Chat.new`, a call on the argument
  that takes a block, inside a block of a method that rescues
  (`expect_raises`), crashes codegen: "BUG: trying to downcast Chat+ <-
  Chat". Leave the block unrestricted (`&`), or yield the parent
  (`provider.as(CrystalLLM::Provider)`). The spec helpers do.
- **The first subclass of a class in `Instrumentation::Value`.** The union
  names a class differently once it has a subclass, so a first subclass
  declared after the union was resolved is a compile error in `Hash`
  (`@entries` again). `Chat` and `Model`, which applications may
  subclass, therefore each have an unused subclass in their own file.
- **A `->` literal that always raises, passed as a recorder.** Its type is
  `Proc(Message, NoReturn)`, and passed through several methods that take
  `Proc(Message, Nil)?` it was never called in larger builds, with no error.
  Build it with the alias (`ProgressRecorder.new do |message|`).
- **Calling `new` through a variable that can hold any Error class.** The
  call is checked against every subclass, and `MCP::TaskError.new` needs a
  task. Loop over such a list with a macro.

## Area reference

The sections follow the order of the code: the transport, providers and
protocols, the operations and values built on them, Chat and what extends it,
and the opt-in pieces.

### Transport

Upstream: `transport/connection`, `error_middleware`, `usage_middleware`,
`signing_middleware`, `json_response`, `log_formatter`, `release_request`,
`event_stream_parser`, and `websocket_connection`.

ruby_llm's transport is a **Faraday middleware stack**. Crystal has no Faraday,
so the port keeps the stack and supplies what Faraday supplied, in Crystal-only
files that say so in their header:

| Faraday / plugin | CrystalLLM |
|---|---|
| `Faraday::Connection` (shared, cached per `Settings`) | `Transport::Connection::Client` |
| `Faraday::Request` and `RequestOptions` (the block argument) | `Transport::Request` and `Request::Options` (`transport/env.cr`) |
| `Faraday::Env` | `Transport::Env` (`transport/env.cr`) |
| `Faraday::Response`, and the hand-built error responses | `Transport::Response` (`transport/env.cr`) |
| `Faraday::Middleware` | `Transport::Middleware` (`transport/middleware.cr`) |
| `request :json`, `request :multipart` (faraday-multipart) | `Transport::EncodeRequest`, `Transport::Multipart` |
| `request :retry` (faraday-retry) | `Transport::Retry` |
| `response :logger` | `Transport::Logger` writing through `LogFormatter` |
| `response :raise_error` (`Faraday::ClientError`, ...) | `Transport::RaiseError` raising `Transport::HTTPError` |
| the adapter (net_http) | `Transport::Adapter`, on the standard library's `HTTP::Client` |
| `config.ssl` Hash of Faraday SSL options | `Transport::SSLOptions` (`transport/ssl_options.cr`) |

`Connection.build` stacks them in ruby_llm's order, outermost first: logger,
retry, usage, request encoding, signing, JSON response, errors, adapter.

- **The request context is typed.** ruby_llm passes collaborators through
  `request.options.context[SOME_KEY]`. Here they are properties of
  `Request::Options`: `provider`, `signer`, `usage_tracker`, `idempotent?`,
  `raw_body?`, `stream_progress`, `stream_reset`, `stream_failure`.
- **`Transport::Response` is the one response type.** `Error#response`,
  `Message#raw`, what `Connection#get/post/patch/delete` return, and a response
  some code builds by hand (`Transport::Response.new(status:, body:, headers:)`)
  are all one. `body` is a `JSON::Any`: the parsed value of a JSON response, a
  String otherwise (binary included; `body_bytes` gives the bytes), JSON null
  when empty. `response.env` is the `Env`, as with Faraday.
- **No `env[:streaming_state]`.** A caller that streams keeps its own state and
  is told to start over, before every attempt, through
  `Request::Options#stream_reset`. `on_data` receives `(Bytes, Int64, Env)`.
- **Network failures.** Faraday's `ConnectionFailed` / `TimeoutError` /
  `SSLError` are Crystal's `IO::Error` (with `Socket::Error`, `IO::TimeoutError`,
  `IO::EOFError`) and `OpenSSL::Error`; `ErrorMiddleware` wraps them in a
  `ConnectionError` whose `cause` is the original. A connection that timed out
  before it opened is a `Transport::OpenTimeoutError` (an `IO::TimeoutError`),
  which is how usage accounting tells a request that was never sent.
- **One connection per request**, as with Faraday's default adapter. What
  `Connection.cache` shares is the `Client` (the stack and its TLS context), not
  a socket, so nothing is shared between fibers. There is no `faraday_adapter`.
- **Proxies** (`Transport::Proxy`, `transport/proxy.cr`): `http_proxy` takes
  `http://`, `https://`, `socks5://`, and `socks5h://` URLs, with credentials
  in the userinfo (percent-decoded as Faraday decodes them). An HTTP or HTTPS
  proxy gets a plain request by its full URL with `Proxy-Authorization`, and a
  CONNECT tunnel for a TLS destination; an HTTPS proxy is reached over TLS,
  verified with `config.ssl`. A SOCKS5 proxy tunnels every connection, with
  username/password authentication when credentials are given; `socks5://`
  resolves the destination locally, `socks5h://` lets the proxy resolve it.
  The open timeout covers the proxy handshake, and the spec safeguard applies
  to the proxy host too. Faraday's net_http adapter has no SOCKS support of
  its own and only uses TLS to an HTTPS proxy for TLS destinations (with a
  default context); the port does what ruby_llm documents instead.
  `WebsocketConnection` honours `http_proxy` (a CONNECT tunnel, or SOCKS5),
  where ruby_llm raises ArgumentError.
- **Environment proxies** (`Transport::EnvironmentProxy`): without
  `http_proxy`, each request, token requests of Google credentials and MCP
  included, takes the proxy `http_proxy`, `https_proxy`, and `no_proxy` name
  for its URL, by the rules of Ruby's `URI#find_proxy`, which Faraday asks: no
  loopback host, no `*` in `no_proxy`, no `HTTP_PROXY` under CGI. WebSockets
  ignore them, as ruby_llm's do. Divergences: they are read for every request
  (Faraday: when the connection is made, for a relative path), and a port in
  `no_proxy` is compared with the URL's own (Faraday drops it from a String).
  Nothing stands for `Faraday.ignore_env_proxy` or a nil proxy on Faraday's
  default connection; use `no_proxy`. `spec_helper.cr` clears the variables,
  and an example sets them with `with_env`.
- **TLS options** (`Transport::SSLOptions`) take Faraday's keys: `verify`,
  `verify_hostname`, `verify_mode` (an `OpenSSL::SSL::VerifyMode`, which wins
  over `verify`), `verify_depth`, `ca_file`, `ca_path`, `cert_store`,
  `client_cert`, `client_key`, `ciphers`, `version`, `min_version`, and
  `max_version`. `cert_store` is a list of CA files and directories that
  replaces the system's trusted certificates, as a Faraday store does;
  `client_cert` and `client_key` are PEM paths. Versions are TLS 1.2 and 1.3
  only, since Crystal's contexts refuse older ones. `context`, a ready
  `OpenSSL::SSL::Context::Client` (no Faraday counterpart), raises
  ArgumentError when combined with any other option.
- **Log filters cannot be timed**: `log_regexp_timeout` is advisory, and
  `[NOT LOGGED: FILTER TIMED OUT]` is written when the regex engine gives up on
  its match limit.
- **WebSockets** use the standard library's `HTTP::WebSocket` for frames over a
  socket the connection opens itself, so the timeouts hold. Text messages are
  Strings, binary messages `Bytes`.
- **No HTTP client shard.** Requests go through the standard library's
  `HTTP::Client`.
- **Spec safeguard**: with `CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK` set (the spec
  helper sets it) the adapter and the WebSocket connection refuse any host that
  is not local (see "Running the specs").

### Providers and protocols

The base: `provider`, `protocol`, `protocol/streaming`,
`binary_streaming`, `stream_accumulator`, `cache_lifetime`, `native_content`,
`replayed_arguments`, `request_shapes` (+ `request_shapes/analysis`),
`stored_uploads`, `tool_namespaces`, `unsupported_operations`, and
`tools/provider_tools`. This section is the how-to for porting a concrete
provider (`providers/**`) or wire format (`protocols/**`).

**File layout.** As upstream: `lib/ruby_llm/providers/acme.rb` ->
`src/crystal_llm/providers/acme.cr` (`CrystalLLM::Providers::Acme < Provider`),
`lib/ruby_llm/protocols/chat_completions.rb` + `protocols/chat_completions/*.rb`
-> `src/crystal_llm/protocols/chat_completions.cr` + `.../chat_completions/*.cr`
(`CrystalLLM::Protocols::ChatCompletions < Protocol`, its mixin modules
`include`d as upstream). Add the `require`s to `src/crystal_llm.cr`, after
`provider`. A module that upstream mixes into a protocol stays a module; its
methods read `@provider`, `@config`, `@connection`, and `@model` as they do in
Ruby.

**Registering a provider.**

```crystal
# The options `register` defines at runtime upstream are declared here.
class CrystalLLM::Configuration
  nilable_string_option acme_api_key
  nilable_string_option acme_api_base
  nilable_string_option acme_protocol # the `<slug>_protocol` override
end

module CrystalLLM
  module Providers
    class Acme < Provider
      protocol :responses, Acme::Responses, batches: Protocols::Responses::Batches
      protocol :chat_completions, Protocols::ChatCompletions
      protocol :files, Protocols::Acme::Files

      def api_base : String
        configured_api_base("acme_api_base", "https://api.acme.ai/v1", endpoints: /\/chat\/completions\z/)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.acme_api_key}"}
      end

      def protocol_for(model : Model?, request : Request) : Protocol.class
        return fetch_protocol("chat_completions") if request.operation == "embed"

        super
      end

      def self.configuration_options : Array(String)
        %w[acme_api_key acme_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[acme_api_key]
      end
    end
  end

  Provider.register :acme, Providers::Acme
end
```

- `protocol name, Klass` registers a protocol; the first is the default.
  `batches: Mod` composes a batch module: the macro defines
  `<Provider>::<Name>WithBatches < Klass` including `Mod` (Ruby builds that
  class at runtime). A provider subclass does not inherit its parent's
  protocols.
- `protocols` is a `Hash(String, Protocol.class)`; `fetch_protocol("name")`
  raises for an unknown name, `protocols["name"]?` does not.
- What Ruby passes to `protocol_for` / `resolve_protocol` as keywords is one
  `Provider::Request` (`operation`, `tools`, `schema`, `thinking`,
  `tool_prefs`, `citations?`, `provider_tools`, `messages`). Operations are
  "embed", "paint", "transcribe", "speak", "moderate", "ocr", "rerank",
  "judge", "animate", "cache", "tokenize"; nil is chat. Signatures:
  `def protocol_for(model : Model?, request : Request) : Protocol.class` and
  `private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
  request : Request = Request.new) : Protocol.class` (assign `name ||= ...`,
  then `super`).
- Instance hooks: `api_base`, `headers`, `retry_delay(response) : Float64?`,
  `parse_error(response)`, `parse_error_code(response) : String?`,
  `error_status(response) : Int32?`, `account_identity : String?`,
  `original_image_detail? : Bool`, `batch_cost_multiplier(*, model : Model,
  component : Cost::Component) : Float64?`, and the private
  `batch_protocol`, `batch_protocol_for(requests)`, `listing_protocol`.
  Class hooks: `display_name`, `capabilities`, `thinking_off_control`,
  `cache_write_input_multiplier`, `models_dev_alias`, `models_dev_model_id`,
  `models_dev_provider_ids`, `open_telemetry_name`, `local?`,
  `assume_models_exist?`, `model_required?(*, operation : String)`,
  `resolve_registry_id`, `deployed_model_id`.
- Private helpers: `configured_api_base(setting, default, example:, endpoints:
  Regex)`, `account_digest(*parts)`, `fetch_protocol`,
  `batch_protocol_for_name`, `resolve_batch_protocol`, `model_id_for`.
- A provider that signs its requests calls `super` in `initialize(config)` and
  then assigns `@connection = Transport::Connection.new(self, @config,
  api_base: ..., signer: ...)`.
- The provider file registers at load time, and the spec helper clears
  `Provider.providers` before each example: a spec registers what it needs.

**Protocol seams.** Every overridable hook is declared in `protocol.cr` with its
full signature, and an override repeats it exactly: Ruby overrides take the
keywords they need and swallow the rest with `**`, which Crystal cannot. Read the
signatures there; the ones every chat protocol writes are:

```crystal
def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                   stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                   thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                   tool_prefs : Payload? = nil) : Payload
def completion_url : String
def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
def stream_url : String
def build_chunk(data : Hash(String, JSON::Any)) : Chunk
def models_url : String
def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
```

`ToolSet` is `Hash(String, Tool)`, `Payload` is `Hash(String, JSON::Any)`,
`Caching` is the `with_caching` options Hash, `false`, or nil, and `tool_prefs`
is `{"choice" => ..., "calls" => ...}`. A parameter Ruby names `with:` is
written `with attachments : Array(Attachment)` (`with` is a keyword; callers
still pass `with:`), and `extend:` likewise `extend source`. The model of a
non-chat operation is its id, a `String?`.

- Unsupported operations: a seam that is not overridden raises
  `NotImplementedError`, and the operation that called it raises
  `Error("<Provider> doesn't support <label>")`
  (`UnsupportedOperations::OPERATIONS`). There is nothing to declare.
- Capabilities asked of the class: `Klass.batches?` is true when the class or
  a module it includes defines `create_batch`; `self.parse_answer_text(message)`
  and `self.parse_web_sources(message)` are overridden by the protocols that
  have them; a provider has files when it registers a `files` protocol.
- Replacing an operation: override it with the base signature, or forward with
  `def complete(messages : Array(Message), **options) : Message` and
  `super(messages, **options)`. Do not change `initialize(provider, model =
  nil)`: providers build protocols with `klass.new(self, model)`.
- A streaming operation takes `on_chunk:` (a Proc or nil) instead of a block:
  `complete(..., on_chunk:)`, `speak(..., on_chunk:)`, `transcribe(...,
  on_chunk:)`. `Provider` offers both forms.
- Private hooks with defaults: `cache_option_names : Array(String)?`,
  `provider_file_references? : Bool`, `provider_file_attachable?(attachment)`,
  `default_large_file_upload_threshold : Float64`,
  `provider_file_upload_options(attachment) : Payload`,
  `supported_attachment?(attachment)`, `portable_raw_content(message)`,
  `apply_tool_search(payload)`, `merge_server_tool_entries(payload, entries)`,
  `sync_response(payload, additional_headers)`, `post_count_tokens(payload)`,
  `parse_streaming_error(data : String) : {Int32?, String?}?`.

- Names: a protocol may nest its own `Streaming`, `RequestShapes`, `Tools`, or
  `Batches` module as upstream does; it does not reopen the base's. Inside one,
  qualify the base's constants (`Protocol::Streaming::StreamState`).
- Read a seam into a local before a call that takes a block
  (`url = completion_url`, then `@connection.post(url, payload) { ... }`): a
  seam that always raises, used as an argument of such a call, does not
  compile into the `NotImplementedError` the operation expects.

**Building payloads.** A payload is a `Hash(String, JSON::Any)` with String
keys. Inside a protocol:

```crystal
payload = json(model: model.id, stream: stream, messages: rendered) # NamedTuple -> Payload
payload["tools"] = json_value(tools.values.map { |tool| {name: tool.name} })
payload = compact(payload)                                          # Hash#compact: drops JSON nulls
payload = Support::Utils.deep_merge(payload, provider_options)
```

`json` / `json_value` are `Support::JSONValue.object` / `.any`: NamedTuples and
Hashes become objects (keys by `to_s`), Arrays and Tuples arrays, Symbols
Strings, any integer an Int64. Read wire data with `data["key"]?`,
`.as_s?`, `.as_a?`, and the `Support::JSONValue` coercions (`string?`,
`integer?`, `truthy?`, `presence`). Uploads are a `Transport::Multipart::Form`
holding `FilePart`s; the seams of the operations that upload return `Body`
(`Payload | Multipart::Form`).

**Requests.** `@connection.get/post/patch/delete(url, payload) { |request|
... }` (the block is captured: no `next`/`break` out of it to the enclosing
method). Inside `track_usage("embedding") { |tracker| ... }` pass `usage:
tracker` to `post`, as upstream passes `@usage_tracker`; `post(..., idempotent:
false)` for a request that creates server-side state. Add headers without
replacing the provider's with `merge_request_headers(request, headers)`.

**Streaming.** `stream_response(payload, additional_headers) { |chunk| }` posts
to `stream_url`, turns each server-sent event into a Chunk with `build_chunk`,
and returns the Message `StreamAccumulator` assembles; `stream_remainder` may
return a last Chunk. A protocol with another framing overrides
`stream_events(url, payload, additional_headers, &handler : Hash(String,
JSON::Any) ->) : Transport::Response`. State lives in a `StreamState` per
request that the transport resets before every attempt; there is no
`env[:streaming_state]` and no Faraday 1 branch. Behaviour kept from upstream: a
stream that has not delivered an event is retried, one that has is not; an error
event, a bare JSON error body, a JSON error between events, and a failed status
all raise the mapped error; an exception from the caller's block is not
retried and not claimed. In `build_chunk`, key streamed tool calls by the
provider's stream index (`ToolCall::Collection` keys are `String | Int64 |
Nil`) and give argument text as `arguments: "<text>"`, which
`StreamAccumulator` grows with `append_arguments_fragment`. Binary streams
(speech) use `stream_binary(url, payload) { |bytes| }`.

**Errors.** `Provider#parse_error` reads the usual error bodies; override it
(or `Protocol#parse_error`, which stream errors go through) for another shape,
`parse_error_code` for the code, and `error_status` for a failure reported in a
2xx body; `error_class_for(status)` names a `Transport::ErrorMiddleware::ErrorClass`
for a status a provider uses in its own way.
`parse_unsupported_parameter(response) : String | Symbol | Nil` turns a 400
into `UnsupportedParameterError`: a String is the request field (also
`request_field`, mapped through `wire_parameters`), a Symbol names the setting
directly and leaves `request_field` nil. A completion body that is not a Hash,
or that `parse_completion_body` cannot read (`KeyError`, `TypeCastError`, the
bare `Exception` of `JSON::Any#[]`), is an `Error` with the response. A failed request's error carries
`request_protocol`, `request_payload`, and `request_shape`; implement
`parse_request_shape(payload) : RequestShape?` with the `shape_*` helpers of
`Protocol::RequestShapes` (kinds, speakers, and rules are Strings).

**Tools.** A protocol renders a tool from `tool.name`, `#description`,
`#parameters_schema` (a `Hash(String, JSON::Any)?`: ruby_llm's `||` fallback
stays), `#provider_options`, `#namespace`, `#namespace_description`, and
`#qualified_name`; `Tool::Flattened.wrap(tool)` answers as the tool under its
qualified name, and `tool.is_a?(Tool::Deferred)` marks one that waits for the
provider's tool search. See "Tools, questions, and schemas" below. Provider
tools (`with_provider_tools`) are `Tools::ProviderTools::Entry` hashes; a
protocol that supports them returns its alias table from `server_tool_aliases`.

**Specs.** `spec/support/fake_provider.cr` defines `FakeLLM::Provider` with
three protocols (`chat` with batches, `bare`, `files`) and a scripted server:

```crystal
require "./support/fake_provider"

FakeLLM.with_server(FakeLLM.message("Hello")) do |provider, requests|
  message = provider.complete([FakeLLM.user("Hi")], tools: FakeLLM.tools, temperature: nil,
    model: FakeLLM.model)
  JSON.parse(requests.first.body)["model"] # => "fake-1"
end
```

Do not subclass `FakeLLM::Provider` in a spec (subclass `CrystalLLM::Provider`):
a subclass makes the type virtual for every spec compiled with it.
`FakeLLM.message`, `.chunks`, `.stream`, `.json`, and `.error` build replies;
the nth request gets the nth reply. For a real provider, point its
`<slug>_api_base` at `TransportSpec.with_server(handler) { |base, requests| }`
(`spec/support/transport_helpers.cr`), which records each request's method,
resource, headers, and body, and assert on the payload it received and the
objects parsed from the canned reply. `crystal build --no-codegen` only checks
code something calls, so specs are what compile a protocol: call every
operation and every hook.

**OpenAI-compatible providers** (`protocols/chat_completions` +
`chat_completions/*`, `providers/openai` + `openai/*`):
`spec/support/openai_provider.cr` is their spec helper (`OpenAISpec`). A
provider on this wire format follows `providers/openai.cr`, and where its
dialect differs it subclasses the protocol:

```crystal
class CrystalLLM::Providers::Acme < CrystalLLM::Provider
  class ChatCompletions < Protocols::ChatCompletions
    include Providers::Acme::Chat # the provider's mixins, as upstream

    private def max_output_tokens_field(model : Model) : String
      "max_tokens"
    end
  end

  protocol :chat_completions, Acme::ChatCompletions
end
```

- Inside `ChatCompletions` and its subclasses the names `Chat`, `Models`,
  `Moderation`, `Rerank`, `Speech`, `Tools`, and `Transcription` are its
  mixins. Write the top-level types in full (`CrystalLLM::Speech`), and a
  provider's own mixin too (`Providers::Acme::Chat`).
- ruby_llm's `module_function` helpers are private methods of the protocol.
  An override keeps the signature and the return type: the base's code is
  compiled against every subclass, so a helper that returns another type in
  one of them stops the base from compiling. `parse_completion_usage`
  returns `Chat::Usage`; `render_message` a `Payload`; `render_content` a
  `Media::Content` (a String, an Array of parts, or nil).
- `Media`, `Tools`, `ContentFilters`, and the predicates of `Images` can
  also be called on the module, as ruby_llm's providers do:
  `Protocols::ChatCompletions::Media.render_parts(content, attachments) {
  |attachment| ... }`. A provider restricts attachments by overriding
  `render_content(content : String?, attachments : Array(Attachment) = [] of
  Attachment) : Media::Content` and `supported_attachment?(attachment :
  Attachment) : Bool`, passing `document_attachments: :none` and the like
  to `Media`. Called on the module, `Media` sends an "original" image as
  "high"; the protocol's own `render_content` asks the provider's
  `original_image_detail?`.
- Wire data is read with `Support::JSONValue.dig?(data, "choices", 0,
  "message")` (nil for anything missing, unlike `JSON::Any#dig?`), and the
  protocol's `truthy_value(value)` and `json_list(value)` stand for Ruby's
  `value || other` and `Array(value)`.
- An error a 2xx body reports is raised with `raise_stream_error(data.to_json,
  data, nil)`, as upstream; `parse_streaming_error` maps its type or code to
  a status.
- An upload is built with `upload_form(provider_options, model: model, file:
  file_part, ...)`, which leaves out nil fields. Assign into a
  `Transport::Multipart::Form`; `merge` returns a Hash of another type.
- Read a private helper in a spec through a seam (`render_payload`,
  `parse_completion_body`, `build_chunk`), or through a private subclass in
  the spec file that calls it.

**The Responses family** (`protocols/responses` + `responses/*`,
`protocols/files`, `protocols/openai/{files,batches,decisions}`,
`providers/openai/responses`) shows the patterns a protocol built on another
one follows:

- A protocol that subclasses a ported one (`Responses < ChatCompletions`)
  overrides its helpers with the same parameter and return types
  (`ChatCompletions::Media::Content` and `Part`, `Hash(String, JSON::Any)` for
  `tool_for`), because the parent's code is compiled for the subclass too. A
  helper ruby_llm repeats word for word in the submodule is inherited instead.
- Every submodule file reopens the class with its superclass
  (`class Responses < ChatCompletions`), and the top file requires the parent,
  then the submodules, then includes them.
- A `module_function` helper another protocol calls on the module
  (`Responses::Chat.parse_usage`, `Responses::Media.render_image`) is a `def
  self.` on the module, and the instance method of that name delegates to it.
- Rendered items and replayed raw items are both `JSON::Any` with String keys;
  where ruby_llm tells them apart by Symbol and String keys, the port decides
  before rendering (`Responses::Tools#namespace_searched_calls` works on the
  messages).
- A Files API subclasses `Protocols::Files` and overrides its private seams:
  `files_url`, `render_upload_fields` (a `Transport::Multipart::Form`),
  `upload_file_field`, `parse_upload_response`, `parse_file_response`,
  `upload_headers`, and `file_headers`.
- A batch module includes `Protocols::OpenAI::Batches` and defines
  `batch_endpoint`, `validate_batch_requests!`, and
  `parse_batch_completion_response(body)`; the batch file is named
  `crystal_llm_batch.jsonl`.
- `annotation` is a Crystal keyword: wire data of that name is read into a
  variable called something else.

**The Anthropic Messages family** (`protocols/anthropic` + `anthropic/*`,
`providers/anthropic`): `spec/protocols/anthropic_helper.cr`
(`AnthropicSpec`) is its spec helper. A host that serves Claude on this wire
format (Bedrock InvokeModel and Mantle, Vertex AI, MiniMax) subclasses
`Protocols::Anthropic`, as upstream:

- Inside it, `Chat`, `Media`, `Models`, `Tools`, `Streaming`, `Batches`,
  `Files`, and `RequestShapes` are its mixins; constants such as
  `BETA_HEADER` resolve through them, `Chat::BETA_HEADER` in full.
- The seams a host overrides are public: `completion_url`, `stream_url`,
  `count_tokens_url`, `render_payload`, `parse_count_tokens_response`,
  `parse_response_model_id`, `parse_model_id`, `thinking_block_binding?`,
  `count_tokens`, `stream_response`, `stream_events`; private:
  `sync_response`, `post_count_tokens`, `beta_headers`,
  `provider_file_references?`.
  Betas are folded with `canonical_beta_headers`, `add_beta`, and
  `join_betas` (Headers in, Headers out).
- `Media` and `Tools` are also called on the module
  (`Media.render_content`), as ruby_llm's `module_function` allows; a host
  that renders its own attachments overrides `append_formatted_content`.
- Whether thinking off is `between_tools` is asked of the provider class:
  `def self.between_tools_off?(model_id : String) : Bool`.
- Stream state (the rebuilt content blocks) lives on the protocol and is
  reset at `message_start`, as upstream.
- A host that does not fetch URLs includes `Anthropic::InlineSources` and
  passes its payload through `inline_payload_sources` (Bedrock, Vertex AI,
  Hetzner's token counting).
- `route_native_tool_calls` turns Claude's `bash` and text editor calls into
  calls of the chat's own tools (`Anthropic::Shell`,
  `Anthropic::TextEditor`). It returns the same Message when there is nothing
  to route, and always takes one, never nil.

**OpenRouter and xAI** (`providers/{openrouter,xai}` + their directories,
`protocols/{openrouter,xai}/*`) each have a Chat Completions and a Responses
dialect; `spec/support/{openrouter,xai}_provider.cr` are their spec
helpers.

- A protocol registered with `batches:` is `<Provider>::<Name>WithBatches`
  (`Providers::XAI::ChatCompletionsWithBatches`): a spec that calls the batch
  helpers subclasses that one.
- xAI's streaming transcription (`protocols/xai/streaming_transcription`)
  speaks a WebSocket that greets with `transcript.created` before it takes
  audio; its spec runs its own local server for that.

**Mistral and Azure** (`providers/{mistral,azure}` + their directories,
`protocols/{mistral,azure}/*`): `spec/support/{mistral,azure}_provider.cr`
are their spec helpers.

- Mistral's Conversations content parses into a `Protocols::Mistral::Content::Parsed`
  (ruby_llm: a Hash of `text`, `thinking`, `attachments`, `citations`).
- `Providers::Azure#azure_base_parts` is a `BaseParts` record whose mode is a
  String ("chat_endpoint", "deployment_base", "openai_v1_base",
  "resource_base"). `azure_deployments` is a `Hash(String, String)?`.
- Azure AI Speech fast transcription takes one `prompt:`, as every protocol
  does; more phrases go in `provider_options: {phraseList: {phrases: [...]}}`.
- `language:` of a transcription is a String or an `Array(String)` of
  candidates (`Transcription::Language`), sent as each ruby_llm protocol sends
  it. `Transcription#language` is a `String?`: where MiniMax and Deepgram
  report no language, it is the one asked for, and nil after several (ruby_llm:
  the Array).
- A document to rerank is a String or a `Hash(String, JSON::Any)`
  (`Rerank::Document`); `CrystalLLM.rerank` converts other Hashes and
  NamedTuples, and raises ArgumentError for anything else, on every provider.
  `Rerank::Result#document` is that union, and `#text` its `String?` half.
- Azure's Cohere protocol keeps the batch operations of `Protocols::Cohere`
  (Crystal cannot undefine them): they raise as on a protocol without
  batches, and `batches?` is false.

**The Gemini family** (`protocols/gemini` + `gemini/*`, `protocols/interactions`
+ `interactions/*`, `providers/gemini`): `spec/support/gemini_provider.cr`
(`GeminiSpec`) and `spec/protocols/interactions_helper.cr` (`InteractionsSpec`)
are its spec helpers. Vertex AI reuses these protocols:

- Inside `Protocols::Gemini`, `Chat`, `Embeddings`, `Images`, `Models`,
  `Speech`, `Tools`, `Transcription`, and `Videos` are its mixins: write
  `CrystalLLM::Speech` and the like in full.
- The pieces a host overrides are separate methods, as upstream:
  `completion_url`, `stream_url`, `count_tokens_url`, `images_url` (with the
  private `image_model_id` and `image_endpoint_action`), `video_url`,
  `video_job_url`, `generated_video`, `embedding_url`, `caches_url`,
  `cache_name`, `cache_model_name`, `transcription_url`. The provider-file
  upload threshold is 7 MB for a provider whose slug is `vertexai`.
  `Gemini::Batches` and `Gemini::Files` are the Gemini API's own: a host with
  other batch and file APIs registers its own modules instead.
- Do not subclass `Providers::Gemini` in a spec: the provider becomes a
  virtual type and the compiler fails when the Gemini specs build together.
  Subclass `CrystalLLM::Provider` and register the protocol you need.
- `parse_count_tokens_response` returns `Int64`, as the seam does: a body
  without `totalTokens` raises where ruby_llm returns nil.
- The Files API waits through the private `processing_poll_interval` and
  `processing_timeout`, which a spec overrides so it never sleeps.

**Vertex AI** (`providers/vertexai` + `vertexai/*`, `protocols/vertexai/*`):
`spec/support/vertexai_provider.cr` (`VertexSpec`) is its spec helper.

- Each publisher speaks its own protocol, nested in the provider as upstream:
  `VertexAI::Gemini < Protocols::Gemini`, `VertexAI::Anthropic <
  Protocols::Anthropic`, `VertexAI::Mistral` and `VertexAI::ChatCompletions <
  Protocols::ChatCompletions`, and the Google services under
  `Protocols::VertexAI` (batch prediction, embedding batches, Cloud Storage
  files, Vertex AI Search ranking, Cloud Text-to-Speech, hosted research).
  `VertexAI::Interactions < Protocols::Interactions` and `VertexAI::Meta <
  Providers::Meta::Responses` (the Muse models) only swap URLs. A
  protocol reaches the provider's `model_path`, `location_path`, and
  connections through `@provider.as(Providers::VertexAI)`.
- Google credentials: `providers/vertexai/google_auth.cr` (Crystal-only)
  supplies what the googleauth gem does: service account keys (a JWT signed
  with the `jwt` shard), gcloud user credentials, workload identity federation
  (`IdentityPoolCredentials`: a subject token from a file or a URL, traded at
  the token endpoint and optionally for a service account's token), and the
  metadata server, found in googleauth's Application Default Credentials
  order. Other kinds raise ConfigurationError. `vertexai_credentials` is
  stricter than a credentials file, as upstream: it takes only a file source
  and `*.googleapis.com` URLs. Every attempt is signed when it is sent
  (`signed_connection`), so a retry carries a fresh token.
- Cloud Storage is spoken through its JSON API (google-cloud-storage has no
  Crystal counterpart): an upload's `provider_options` are fields of the
  object resource.
- Names that say `ruby_llm` upstream say `crystal_llm` here: the batch job's
  display name and labels (`crystal_llm_batch_id`,
  `crystal_llm_request_count`) and the `crystal_llm_batches/` and
  `crystal_llm_uploads/` folders.
- Specs: `VertexSpec.with_server(handler) { |provider, requests, base| }`
  serves the OAuth token exchange at `/token` (the key's `token_uri`) and
  leaves those requests out; `VertexSpec::Router` answers by method and path,
  and `VertexSpec::Storage` plays Cloud Storage. The hosts no option
  configures (Cloud Text-to-Speech, Cloud Storage, a regional Vertex AI host)
  go to the local server through `VertexSpec.hosts`, the stand-in for the host
  stubs ruby_llm gives WebMock.

**Bedrock** (`providers/bedrock` + `bedrock/*`, `protocols/converse` +
`converse/*`, `protocols/invoke_model` + `invoke_model/*`, `protocols/bedrock/*`):
`spec/support/bedrock_provider.cr` (`BedrockSpec`) is its spec helper.

- SigV4 is upstream's own implementation (`Bedrock::Auth`, on `openssl/hmac`).
  `bedrock_credential_provider` is a
  `Bedrock::CredentialProvider` (an abstract `credentials : Credentials`).
  Every attempt is signed when it is sent (`signed_connection`), and the time
  comes from `Bedrock::Auth.clock`.
- `Bedrock::Connection` drops the leading slash of a path, as upstream, and
  carries the base URL's query over to each request, as Faraday does.
- Streams are AWS event stream frames, decoded by the Crystal-only
  `Protocols::Bedrock::EventStream::Decoder` (the aws-eventstream gem's part
  that Bedrock uses); `EventStream#stream_events` takes the JSON body as a
  String. S3 is spoken through the Crystal-only `Protocols::Bedrock::S3Client`
  (PutObject, HeadObject, GetObject, ListObjectsV2), standing in for
  aws-sdk-s3.
- Protocols reach the provider's Bedrock-only members by casting
  `@provider.as(Providers::Bedrock)` (an ivar, which is a virtual type: a
  cast of the constructor's argument fails to compile when another provider
  builds every protocol). The Mantle protocols get their connection from an
  `initialize` the `Mantle` module defines in the including class (`macro
  included`), since a module's `initialize` gives a class no constructor.
- Names that say `ruby_llm` upstream say `crystal_llm` here: the job names
  (`crystal-llm-...`, `crystal-llm-embed-...`), the embedding record ids
  (`cllm-...`), and the `crystal_llm_batches/` and `crystal_llm_uploads/`
  folders.
- Specs: `BedrockSpec.frame`, `.event`, `.chunk_event`, and `.exception` build
  event stream frames; `BedrockSpec::S3` plays S3 under `/s3` of a local
  server (`BedrockSpec.with_s3`, which points `S3Client.default_endpoint` at
  it); `BedrockSpec.expected_signature` recomputes a signature the way an AWS
  signer does.

### Standalone operations

Upstream: `accounting/operation`, `embedding`, `embedding_request`, `moderation`,
`image`, `video`, `video_job`, `speech`, `speech_chunk`, `transcription` +
`transcription/{segment,wav_audio}`, `transcription_chunk`, `ocr`, `rerank`,
`tokenization`, `cached_content`, `research_job`, `judgment`, `score`, `batch`,
`fallback`, and `chat/tool_call_ids`. The module-level entry points (`CrystalLLM.embed`, `.paint`, `.transcribe`, ...)
forward to the class-level ones (`Embedding.embed`, ...).

- **Constructors keep ruby_llm's keywords** (`Embedding.new(vectors:, model:,
  sparse_vectors:, input_tokens:, reported_cost:)`), so a protocol builds a
  result as upstream does. A `raw:` or other provider value is stored as
  `JSON::Any` and may be given as one, as a Hash, or as a NamedTuple; counts
  take any integer.
- **Embedding vectors have a raw view and a float view.** `raw_vectors` /
  `raw_vector` hold what the provider returned (`Embedding::RawVector`:
  `Array(Float64)`, `Array(Int64)` for int8 and binary types, an encoded
  String for `encoding_format: "base64"`, or nil for an empty row), which is
  what ruby_llm's `vectors` / `vector` return. `vectors` / `vector` read them
  as `Array(Float64)`: integers convert, an empty row reads as `[]`, and an
  encoded String raises `Error`.
- **Bytes are `Bytes`** (`Image#to_blob`, `Speech#data`, `Video#data`,
  `SpeechChunk#data`); the constructors also take a String holding them.
- **An entry point's `provider_options:` and `metadata:`** take a NamedTuple
  or a Hash (`provider_options: {speed: 1.5}`) and become
  `Hash(String, JSON::Any)`.
- **A streaming entry point takes a block or `on_chunk:`**
  (`Speech.speak`, `Transcription.transcribe`).
- **`Accounting::Operation(T)`** is generic in the result: `details:` and
  `report:` are `Proc(Event, T, Nil)`, `default:` names the configuration
  option (`:default_embedding_model`), and `run(**fields) { |provider,
  model| ... }` takes a captured block. A result type an event carries must
  be in `Support::Instrumentation::Value`.
- **`Image.paint` has two forms**: without `count:` it returns an Image (the
  first, when the provider sent several; Error when it sent none), with
  `count:` an `Array(Image)`.
- **Job states are structs.** What a protocol reads from a poll is a
  `VideoJob::State` (`parse_video_job_status`, `refresh_video_job`) or a
  `ResearchJob::State` (`refresh_research_job`, `cancel_research_job`),
  where ruby_llm returns a Hash: `VideoJob::State.new(status: :completed,
  raw: body, error: ..., reported_cost: ..., tokens: ...)`.
- **Batches.** A request and a batch's description stay
  `Hash(String, JSON::Any)` (keys in `batch.cr`'s header; a reported cost
  travels as `Cost#to_h`); one answer is a `Batch::Result` (ruby_llm's
  `[index, result, failure_status, billed]`). A batch module includes
  `Batch::Helpers` and returns `parsed_batch_result(index, custom_id, body) {
  ... }` or `Batch::Result.new(index:, failure_status: batch_failure(...))`.
  `Configuration#batch_store` is a `Batch::Store`; a persistence record that
  stands for a chat includes `Batch::ChatRecord`.
- A callback that polls or collects its own batch while an answer is handed
  over delivers nothing. When a callback raises, only its own slot is given
  back, for the next poll to deliver; an answer the chat already holds is not
  given back unless a store's delivery rolled it back.
- `Batch#chats` is an `Array(Chat?)?`, as in ruby_llm: a store's `fetch`
  passes nil for a chat that no longer exists (`Batch.new` takes an
  `Array(Chat)` or an `Array(Chat?)`), and that slot's answer, or its billed
  usage, is reported once, with no chat, when the batch completes.
- Batch stages real chats (`Chat#render`, `#complete?`, `#add_completion`,
  `#add_usage_entry`); the ids of a batch answer's tool calls are derived from
  `[provider, batch id, index]`, the index an integer as in ruby_llm.
- **Specs** drive the entry points through `spec/support/fake_operations.cr`:
  `FakeOps.with_server(replies) { |requests| CrystalLLM.embed("Hi", model:
  "embed-1", provider: :fakeops) }` speaks every operation, and
  `FakeOps.record` returns an instrumenter that keeps each event.

### Tools, questions, and schemas

Upstream: `tool`, `tools/search`, `question`, `input_required_error`,
`support/rescuable`, `chat/tool_call_ids`, `chat/tool_call_state`,
`chat/tool_concurrency`, `chat/tool_search`, `chat/tool_sequences`, and
`schema` (the in-tree counterpart of the schematist gem).

**Defining a tool** reads as in ruby_llm, with types on `execute`:

```crystal
class Weather < CrystalLLM::Tool
  description "Gets current weather for a location"
  parameter :units, description: "metric or imperial" # optional: describes an argument

  def execute(latitude : Float64, longitude : Float64, units : String = "metric")
    {temperature: 21.5, units: units} # any value: see Tool.result
  end
end

Weather.new.call(latitude: 52.52, longitude: 13.405)     # keywords, or
Weather.new.call(tool_call.arguments, tool_call: tool_call) # the Hash the model sent
```

- **The `execute` signature is read while compiling**, where ruby_llm reads
  `method(:execute).parameters` at run time. `Tool#call` validates the
  argument names as ruby_llm does (`{"error" => "Invalid tool arguments:
  missing keyword: x"}`, `unknown keyword: y`), converts each JSON value to
  the argument's type (`String`, integers, floats, `Bool`, `Array(T)`,
  `Hash(String, T)`, enums, nilable types, unions, `JSON::Any`, anything with
  `from_json`), and calls `execute`. A value of the wrong type is an
  `Invalid tool arguments: <name> must be <type>` result (Crystal-only). An
  argument without a restriction receives the `JSON::Any`.
- **Inferred parameters carry the JSON Schema type of the Crystal type**
  (ruby_llm infers "string" for every keyword; an untyped argument still is
  one). A `parameter` declared without `type:` takes the type of the `execute`
  argument of its name. `parameters` takes a schema Hash, a `Schema` class or
  instance, or a block in the Schema DSL, and is authoritative as upstream.
- `tool_call` is the reserved argument that receives the ToolCall. A Ruby
  `**extra` is an argument restricted to `Tool::Rest`; a splat in `execute`
  is a compile error that says so.
- **Results**: `Tool.result(value)` normalizes what `execute` or a handler
  returns into `ToolResult` (`String | JSON::Any | Attachment | SearchResults |
  Array(Attachment | JSON::Any) | Tool::Halt | Tool::BackgroundResult`). Hashes, NamedTuples, numbers,
  and nil become `JSON::Any`; an Array that holds an Attachment keeps its
  parts. `Tool.split_result(result)` returns `{text, attachments}` for the
  tool result message, raising ArgumentError for a mix that is not Strings and
  Attachments, as upstream.
- **`halt` raises** `Tool::HaltSignal` (Crystal has no `throw`); `Tool#call`,
  and `Tool.halting { }` for a caller, turn it into the `Tool::Halt` result. A
  tool must not rescue `Exception` around `halt`.
- **`ask`** returns a `String?` (free text or `choices:`), `true`/nil (`url:`),
  or a `Hash(String, JSON::Any)?` (a block of fields, in the Schema DSL).
  Outside a chat it raises `InputRequiredError`, whose `to_h` is the state a
  chat saves; `Tool#resume_call(state, arguments, tool_call:)` runs the call
  again with the answers.
- **`rescue_from`** (`Support::Rescuable`, shared with Agent and MCP) is a
  macro: a block handler becomes a method of the class, a `with:` handler is
  called with the exception or with nothing as it declares, class names given
  as Strings resolve when the handlers are compiled (an unknown name never
  matches), and the errors ruby_llm raises at declaration are compile errors.
  `rescue_handler_for(exception, within:)` returns the handler's method name
  or nil. `Tool#rescue_with_handler` returns a `ToolResult`.
- Class-level declarations are copied to a subclass when it is defined
  (`Tool.declarations`). `Tool::Deferred` and `Tool::Flattened` are Tools that
  forward the tool surface to the tool they wrap (`#tool`).
- **`timeout`** cannot interrupt a running fiber. A timed call runs in a child
  fiber, stops at its next `Support::Cancellation` checkpoint, and is left
  behind after a short grace when it never checks: the chat goes on with the
  timeout's error, and what the call returns later is dropped.
- **`background`** tools need a provider whose `background_tool_calls?` is
  true. Such a call answers with a `Tool::BackgroundResult` first (see "Chat").
- `DynamicTool.new(name, description, schema) { |arguments| ... }` remains for
  a tool whose shape is only known while the program runs. A tool whose
  arguments are only known then (MCP) overrides `call`, `name`, `description`,
  and `parameters_schema`.
- Tasks (`Tool#resume`, `Tool#task`, the "task" branch of `resume_call`) and
  `MCP::Result` results are in `ToolResult`; see "MCP and tasks".

**Schemas.** ruby_llm 2.x dropped its schema DSL for the schematist gem. There
is no such shard, so `src/crystal_llm/schema.cr` is `CrystalLLM::Schema`, a
port of schematist 1.1.0, and the one way to describe a schema: tool
`parameters`, the fields of `Tool#ask`, and `Chat#with_schema`.

```crystal
class PersonSchema < CrystalLLM::Schema
  string :name, description: "Full name"
  integer :age, required: false
  object :address do
    string :city
  end
  array :tags, of: :string
end

PersonSchema.new.to_json_schema                   # a Draft 2020-12 document
CrystalLLM::Schema.build { string :city }         # at run time (schematist's Schema.create)
```

- Blocks run with the object they describe as their receiver (`with ... yield`),
  so nested blocks read as in Ruby; the object is also the block's parameter.
- `to_json_schema` returns the schematist document (`$schema`, `title`, then
  the schema itself: no `{name, description, schema}` envelope and no `strict`
  key). `Tool::SchemaDefinition` strips
  `$schema` and `title` for tool parameters, as upstream.
- `Chat#with_schema` takes what upstream takes: a Hash or NamedTuple (or its keywords), a
  `Schema` class or instance, or anything with `to_json_schema` (a class is
  instantiated first); and, Crystal-only, a `JSON::Serializable` type (see
  "Chat").
- Values given as Procs resolve for each instance when it renders
  (schematist's `resolve_runtime_values`), wherever a value is taken: options
  (`enum: ->(schema : TicketSchema) { schema.statuses }`), annotations and
  keywords (`description -> { ... }`), and inside Arrays and Hashes. With no
  `instance_exec`, a Proc takes no argument or the schema instance, typed as
  its class (ruby_llm: `instance_exec` for arity 0, `call(self)` otherwise).
  Until rendering, the `JSON::Any` tree holds a placeholder
  (`{"$crystal_llm.deferred": n}`) for each Proc, kept in
  `Schema::Values` for the program's lifetime; `to_json_schema` replaces
  them. A Proc returning a Proc does not compile.
- Not ported from schematist: the deprecation warning of `object reference:`
  (it is accepted as `of:`).

**What they need from Chat.** The pieces above name the smallest contracts
they need from the chat:

- `Question::Conversation` (include it in Chat): `answer(question : Question,
  value : JSON::Any?, values : Hash(String, JSON::Any))`, `decline(question :
  Question, note : JSON::Any?)`, `approve(question : Question, *, remember :
  Bool, arguments : Hash(String, JSON::Any)?)`. `Question#answer(value = nil, **values)` converts its arguments and
  calls these; `Chat#answer(question_or_id, value = nil, **values)` is the
  public form on top.
- `Chat::ToolSequences` and `Chat::ToolSearch` are modules of private methods.
  Their headers list the members they read: `tools`, `deferred_tools`,
  `messages`, `@provider`, `@model`, `@protocol`, `@tool_deferrals`,
  `input_pending?(call)`, and `execution_decision(call)`.
- Running a call, as `Chat#invoke_tool` and `Chat#rescuing_tool` do upstream
  (`spec/support/tool_helpers.cr` has it whole):

  ```crystal
  result = Tool.asking(tool, input) do
    Tool.halting do
      begin
        input ? tool.resume_call(input, arguments, tool_call: tool_call) : tool.call(arguments, tool_call: tool_call)
      rescue error : InputRequiredError | CancelledError | Tool::HaltSignal
        raise error
      rescue error : Exception
        tool.rescue_with_handler(error)
      end
    end
  end
  ```

  `InputRequiredError#to_h` is the input to save for the paused call.
- `Chat::ToolConcurrency.run("fibers", tool_calls, exclusive:, paused:,
  workers:, on_result:, config:) { |tool_call| ... }` is generic over what the
  block returns, returns `Array({ToolCall, T}?)` (nil for a call whose round
  never ran), and raises ArgumentError for a mode that is not "fibers" (ruby_llm
  returns nil). Each call runs with the caller's `Support::FiberStorage`.
- `Chat::ToolCallState` keys by `ToolCall#id`; inputs are `Hash(String,
  JSON::Any)`, decline notes `JSON::Any`, and a remembered identity is
  `{namespace, name}`. `dup` copies it for a copy of the chat.

### Chat

Upstream: `chat`, `chat/agent_run`, `context_budget`, `message_queue`,
`ownership`, `rescuable`, `run`, `chat/file_references` (see "File stores"),
`context`, `prompt` + `prompt/context`, `workflow`, and
`Configuration#context_budget`; plus the Crystal-only `chat/typed_schema`.

**Building and asking.** `Chat.new(model:, provider:, protocol:,
assume_model_exists:, context:)` takes keywords only (`CrystalLLM.chat(...)`
and `context.chat(...)` forward them). The loop is upstream's: `ask` / `say`
(`ask_later` + `complete`), `ask_later`, `generate`, `run_tools`, `step`,
`complete`, `complete?`, `waiting?`, and the queue (`queue`,
`queued_messages`, `withdraw`, `join_queued_messages`). A streaming block is an
overload of each: `chat.ask("Hi") { |chunk| ... }`; inside, the block travels
as `on_chunk : Protocol::ChunkHandler`, so the persistence-facing
`continue_turn(steering_only:, on_chunk:)` takes it as a keyword.

**Values.** Every Symbol upstream keeps is a String: tool keys (`tools`,
`deferred_tools`), roles, the tool choice (`"auto"`, `"none"`,
`"required"`, or a tool's key), `tool_options[:calls]` (`"one"`, `"many"`,
or the Integer cap), and the concurrency mode (`"fibers"`). Option Hashes are
`Hash(String, JSON::Any)`: `provider_options`, `schema`, `caching`,
`compaction`, `context_budget`, `thinking`, and `tool_prefs` (`{"choice",
"calls"}`); the setters take a NamedTuple, a Hash, or keywords.

- **Tool choice** is a String, as ruby_llm's is a Symbol, so a tool named
  "auto", "none", or "required" cannot be told from the mode there either. A
  Tool class given as the choice names the registered tool of that class or a
  subclass, else `[namespace, tool_name]` joined.
- **`with_caching`** keeps an options Hash, `false`, or nil: no argument or
  `true` is `{}` (the provider's default), keywords or a Hash become String
  keys, a `Time::Span` ttl is its seconds, a CachedContent is `{"id" =>
  name}`, and nil raises ArgumentError. ruby_llm's String form
  (`with_caching("cachedContents/...")`) is `with_caching(id: "...")`.
- **`with_tool_options`** takes keywords; an omitted one is left alone and nil
  resets it. An unknown option does not compile (ruby_llm raises).
- **`with_fallbacks(*models, on:, drop_unsupported:)`**: `on` is an exception
  class or an Array of them. Dropped parameters are named by Strings, so a name
  among the chat's own settings (`temperature`, `max_output_tokens`,
  `thinking`, `citations`) is that setting when the chat set it, and a provider
  option otherwise.
- **Concurrency** is fibers only (`concurrency: true` or `:fibers`).
- **Callbacks** receive their arguments as block parameters, the `around_*`
  ones included: `around_tool_call { |tool_call, run| run.call }` and
  `around_join { |queued, join| join.call }` (`Chat::Join#call(**attributes)`).
  `after_tool_result` receives a `Tool::Content`.
- **Tool call ids**: `Chat::ToolCallIds.new(namespace:)` keeps the parts as JSON
  values, so `["openai", "batch_1", 0]` hashes to ruby_llm's id.
- **What a paused call comes to** is `Chat::PAUSED` (a `Chat::Paused`), and
  running a call gives a `Chat::ToolOutcome` (`ToolResult | Paused`).
- **Instrumentation**: `Support::Instrumentation::Value` holds Chat,
  ToolResult, `Thinking::Config`, and `Array(Hash(String, JSON::Any))`.

**Compaction, validation, timing, and limits** (2.3.0).

- **`with_compaction(model:)`** and `compact(model:)` take an id or a Model; a
  Model is kept as the Hash of its id and provider (`Chat.compaction_options`).
  `compact` returns `Message?`: nil when nothing comes before the latest turn.
  A protocol says what it compacts itself with `server_compaction?` and
  `manual_compaction?`; `Chat::Compaction` writes the summary otherwise.
- **`with_schema(schema, validate:, retries:)`**: a validator is a Proc or an
  object with `call(JSON::Any)`, or a class whose `new` takes the answer as a
  `Hash(String, JSON::Any)` and that has `valid?` and `errors`. Errors are a
  String, a list, an object with `full_messages`, or nil. A Proc literal given
  to an agent's `schema` becomes a method of the agent.
- **`with_tool_options(cost:)`** sums dollars as `BigDecimal`, so decimal costs
  add up exactly.
- **`around_tool_call`** callbacks return the call's result: what their block
  returns, or `run.call`'s value when it is the last expression.
- **`Chat::Timing.clock`** is the clock of the `chat.crystal_llm` figures
  (`time_to_first_chunk`, `output_tokens_per_second`); specs replace it.
- `scoped_callbacks(after_message: ->(message : Message) { ... }) { }` takes
  Procs by name, and a copy of the chat leaves them behind.

**The prepended modules.** ruby_llm prepends `AgentRun`, `Rescuable`, and
`Ownership`, which wrap each operation with `define_method`. Here they are
included, and each operation runs inside `owned { rescued { agent_run { ...
} } }` itself (the same nesting: ownership outermost). A `rescue_from`
handler's value stands in for the operation's only when it has the
operation's type (a Message for `ask` and `generate`, the chat for `ask_later`
and `run_tools`); otherwise the exception is raised again.

**`@[Raises]` on the operations (Crystal 1.21 compiler bug).** The compiler
marks a method that raises only through a call it is still compiling (a
recursion) as one that cannot raise, and which methods it hits depends on
compile (require) order. A call to such a method inside `begin` gets no
landing pad, so its `rescue` and `ensure` never run. Chat's operations
recurse through tools, sub-agents, and `rescue_from` handlers, and `ask` is a
one-line delegate, so the public operations carry `@[Raises]`: without it,
`rescuing_with` and `expect_raises` around `chat.ask` missed the exception in
some spec orders.

**Seams for Agent.** `agent_class=` (a class extending
`Chat::AgentRun::AgentClass`: `name`, `description`), `running_agent { }`,
`rescuer=` (a `Chat::Rescuable::Rescuer`) and its Crystal-only `:nodoc:`
reader `rescuer : Rescuer?`, `rescuing_with(agent) { }`, and
`agent_callback_receivers`. The agent run marker is a FiberLocal; fibers a run
spawns carry it with `Support::FiberStorage`. A persistence layer runs a
record's operations through the agent that configured its `to_llm` with
`chat.rescuing_with(chat.rescuer)` (yields) and `chat.running_agent(&block)`.

`running_agent` captures its block and has no yielding form: the event it
opens goes through `CrystalLLM.instrument`, whose instrumenters take a
captured block, and Crystal does not allow `yield` inside one ("can't use
`yield` inside a proc literal or captured block"). So a wrapper cannot call
`super` inside it reliably (see "`super` inside a captured block" under
Compiler pitfalls): from a *module* method it resolves to the method itself,
and from a method defined in the class body it compiles only while no call
reaching the method passes a named argument. Run the parent's body through a
method of another name instead: the module's `ask_later` calls
`ask_later_body(message, attachments)`, and the wrapper
`running_agent { ask_later_body(message, attachments) }`.

**Seams for persistence.** `run=` (a `Chat::Run` subclass: `record_usage`,
`record_progress`, `chat_id`, `cache_key`, `owner`, `cancellation_requested?`,
`interrupted_by?`), `message_queue=` (a `Chat::Queue` subclass; the in-memory
one is built on first use), `tool_call_state=` (a `Chat::ToolCallState`
subclass), `messages=` (Messages, attribute Hashes, NamedTuples, or records
with `to_llm`, mixed), `usage_entries=`, `add_message`, `prepare_message(&taken)`,
`add_completion(response, record_usage:)`, `add_usage_entry`,
`take_queued_messages(steering_only:)`, `run_around_join(queued) {
|attributes| }`, `raise_if_pending_tool_calls!`, `close_unfinished_tool_calls`,
`continue_turn`, `placeholder?(message : Message?) : Bool` (public and
`:nodoc:`, where upstream's is private and the persistence layer's
`remove_abandoned_placeholder` calls it with `send`), and the callbacks.
Messages point back with `Message::Conversation`.

**Crystal-only: typed structured output.** `with_schema(T)` for a type that
includes `JSON::Serializable` derives the schema from its instance variables
(nilable ones optional, `@[JSON::Field(key:)]` honoured, nested types and
arrays described), and `ask_as(message, T)` asks and returns `T.from_json` of
the answer, raising SchemaResponseError for an answer without content.

**Context** forwards every entry point with `context: self`, each with the
signature of its module-level counterpart (`judge` and `mcp` included; see
"Judge" and "MCP and tasks").

**Prompt** renders compile-time ECR templates (`<name>.txt.ecr` under the
roots) where ruby_llm reads ERB at run time. `Prompt.render` and
`CrystalLLM.render_prompt` are macros taking a String literal; `render
"partial"` inside a template is a macro too, resolved next to the current
template as upstream. A missing file still raises PromptNotFoundError when
rendered. Roots: `app/prompts` (relative to where the compiler runs) first,
then those added at the top level of a file, before the renders they serve,
with `Prompt::Roots << "path"` or `Prompt::Roots.push "path"` (ruby_llm's
`Prompt.roots << path` / `push`), or `Prompt.add_root "path"`. These are
compile-time macros on the `Prompt::Roots` type: a macro cannot be reached
through the value `Prompt.roots` returns, and a directory added while the
program runs could hold no compiled template, so `Prompt.roots << path` and
`Prompt.roots.push` are compile errors that name `Prompt::Roots`.
`Prompt.roots` is the `Prompt::Roots` (an `Enumerable(String)`; `each` and
`to_a` give the directories in lookup order), and `Prompt.path` and the
PromptNotFoundError message read the same list. Chaining (`Prompt::Roots <<
"a" << "b"`) does not work: write one call per root, or `push "a", "b"`.
Locals are local variables of the template when their names are valid Crystal
locals, and all are in `local_assigns` (a NamedTuple:
read an optional one with `local_assigns[:name]?`). The template's context is
the top-level `CrystalLLMPromptContext`, so its constants resolve as the
application's. There are no Prompt instances; `Prompt.path(name)` gives the
resolved path.

**Workflow**: the context is a Payload with String keys (`"workflow_id"`, ...),
metadata is JSON, and a missing block does not compile. Child fibers inherit
the workflow through `Support::FiberStorage`.

**Specs** drive chats through `spec/support/chat_helpers.cr`:
`ChatSpec.with_server(replies) { |requests| CrystalLLM.chat(model: "fake-1") }`
talks to the FakeLLM server (models fake-1..3 in the registry, priced), and
`ChatSpec.script(replies)` + `ChatSpec.scripted_chat` answer `complete` from a
script (Messages, exceptions, or Procs given the `ChatSpec::Call`), as
ruby_llm's specs stub `provider.complete`.

### File stores

Upstream: `file_store`, `file_store/{memory,directory}`, `file_store/converters`
+ `converters/{text,ocr,office}` + `office/{zip,markup,prose,outline,workbook}`,
`file_store/tools` + `tools/{base,list,read,search,write,edit,delete}`,
`chat/file_references`, `Chat#with_file_store` / `#file_store` and their
wiring (the request view, `record_shown`, spilling long results, describing
attachments a provider refuses, `forget` on `with_context`), and
`Configuration#file_converters`.

- **Stores** subclass `FileStore` and implement `list(prefix : String? =
  nil) : Array(StoredFile)`, `[](path : String) : StoredFile?`, `read(path) :
  String` (the bytes), `write(path, content : String | IO, content_type :
  String? = nil) : StoredFile`, and `delete(path) : StoredFile?`; the base
  raises `NotImplementedError` for each, as upstream. `[]?` is `[]`.
  `with_lock(&)` is a reentrant `Mutex`; `Directory` adds `flock(2)` on its
  root. `Directory` opens files with `LibC.open` and ruby_llm's flags
  (`O_NOFOLLOW`, `O_NONBLOCK` to sniff, `O_EXCL` for the temporary file):
  POSIX only. A failure ruby_llm rescues as `SystemCallError` is an
  `IO::Error` (`File::Error` included); the file tools answer with its
  `os_error` message, which names no host path.
- **Native editors** reach the file tools through arguments the model never
  sees: `insert_line`, `whole_lines`, and `end_of_file` of `Tools::Edit`, and
  `Tools::Read#folder?`.
- **Converters** are `FileStore::Converters::Base` objects (`call(attachment)
  : String?`, `local? : Bool`), Procs taking an Attachment (their value
  counts when it is a String), or `Converters::Text` / `Converters::Office`
  given as classes, whose class methods are upstream's module functions.
  `Converters::Block.new(local: true) { |file| ... }` is a local one from a
  block. `Configuration#file_converters` is a `Converters::Registry` (ruby_llm:
  a Hash): `[]=`, `[]?`, `has_key?`, `each`, `to_h`, and assignment of a Hash or
  NamedTuple. A context's copy dups it. `Converters::OCR.new` takes the
  keywords of `CrystalLLM.ocr`.
- **Office** is upstream's own reader, ported whole: zip central directory
  with Zip64, inflate through the standard library's `Compress::Deflate`
  with ruby_llm's limits, and the left-to-right tag scanner (`Markup`, whose
  kinds are the `Markup::Kind` enum). Excel dates are computed without
  `Time`, so every serial Excel allows reads as a date. No converter
  upstream runs an external program or needs a gem, so none does here.
- **Tools** take `store : Proc(FileStore)`, `config : Proc(Configuration)`,
  and `written : Proc(StoredFile, Nil)`; their `execute` arguments are typed
  (`Int64?`, `Bool?` for the `["boolean", "null"]` ones), so a value of the
  wrong type is an "Invalid tool arguments" result where ruby_llm calls
  `to_s`. `search_files` uses PCRE2; a match past its match limit stops the
  search as ruby_llm's `Regexp.timeout` does.
- **`with_file_store(store = :memory, *, inline_limit = 10_000, tools =
  %w[read write edit])`**: *store* is a FileStore, a folder path (String or
  Path), `:memory`, or nil; tools are Symbols or Strings, held as Strings.
  An unknown keyword, `false`, or an object that is no store does not
  compile; `:redis` and a bad limit raise as upstream. ruby_llm's
  `DEFAULT_STORE` and `store_lambda:` belong to the Rails integration and
  are not ported.
- **Spec seams**: the limits ruby_llm's specs stub as constants are
  `class_property` values specs lower (`FileStore.cached_texts`,
  `Converters::Office.max_size`, `Tools::List.max_files`,
  `Tools::Read.max_lines` / `max_characters` / `max_line`,
  `Tools::Search.max_matches` / `max_characters` / `max_context` /
  `max_seconds`); the constants keep upstream's values.
  `spec/support/file_store_contract.cr` holds the shared store examples as
  macros (`it_behaves_like_a_file_store { build }`).

**What CodeExecution and Agent consume** (upstream's calls):

- `Chat#file_store : FileStore?`, `FileStore#local_root : String?`
  (`Directory#root`; nil for Memory), `list`, `[]`, `read`, `write`,
  `delete`, `delete_folder`, `exist?`, `with_lock`, `read_digest(path)`,
  `record_read(path, digest)`, `text(path, config:)`,
  `text_with_digest(file, config:, local:)`, `attachment(path, file:)`,
  `store_attachment(attachment) { |new_file| }`, and the class helpers
  `FileStore.path`, `.inside?`, `.match?`, `.filename`, `.digest`,
  `.content_type_for`, `.bytes`.
- `Chat::FileReferences#attached_files(messages) : Array(StoredFile)` (the
  attachments to copy into a run, without `read_file` results),
  `#store_attachment`, `#store`, `#inline_limit`, `#tools`;
  `FileReferences.validate(store, inline_limit:, tools:)` and `.resolve(store)`
  for an Agent's `file_store` macro, and `FileStore::Tools.names(tools)` /
  `.classes(names)` to build the tools elsewhere.
- Code execution joins them as upstream does (see "Code execution"):
  running code in `local_root`, copying attachments into a run, reporting
  files code writes to `after_file_write`, and `CodeExecution.describer`.

### Sandbox and MXC

Upstream: `sandbox`, `sandbox/{landlock,mxc}`, `Configuration#sandbox`
(`Sandbox::Value`: a `Runner` or `MXC::Sandbox`, its class, or its class
name), and `CrystalLLM.sandbox`.

**What mxc is.** ruby_llm runs code through the mxc gem, a Ruby binding to
Microsoft's MXC sandbox SDK (Rust; a fork that adds Landlock and resource
limits). There is no Crystal counterpart, so `src/crystal_llm/mxc.cr` +
`mxc/*` (Crystal-only, `CrystalLLM::MXC`) port what ruby_llm uses: the gem's
Ruby layer (`Sandbox` policy with its class-level declarations, `Result`,
`Chunk`, `Availability`, `Configuration`, `Preflight`, `StartupFailure`,
`Error`/`UnsupportedError`) and the SDK's two Linux backends:

- **Bubblewrap** (`mxc/bubblewrap.cr`): the SDK's argument builder (baseline
  read-only binds, `/var/run` link, `--dev`, `--proc`, `--tmpfs /tmp`, policy
  mounts deepest last with the strictest intent per path, denied files behind
  `/dev/null`, `--clearenv` plus `PATH`/`HOME`/`TERM` overlaid with the env,
  `--unshare-{user,pid,ipc,uts,net}`, `--die-with-parent`, `--as-pid-1` with
  limits) and its probe (`bwrap --version` >= 0.5.0, then a namespace probe).
  `--json-status-fd` tells a sandbox that never started its command, for
  `StartupFailure`.
- **Landlock** (`mxc/landlock.cr`): ABI probe (`landlock_create_ruleset`
  with `LANDLOCK_CREATE_RULESET_VERSION`; ENOSYS, EOPNOTSUPP, ABI < 3 refused
  with the SDK's messages), the filesystem plan (policy grants, the
  baseline, device files, `/proc`, a private `TMPDIR`; denied paths carved
  out of the baseline, refused inside a policy grant; narrowing refused),
  rights per ABI, TCP and signal/abstract-socket scoping, and the SDK's
  seccomp filter (sockets but `AF_UNIX`, `AF_UNIX` too below ABI 9, datagram
  socketpairs, io_uring, SysV/POSIX IPC, keyrings, `TIOCSTI`/`TIOCLINUX`,
  other ABIs, metadata changes by path). The ruleset and the BPF program are
  built before the fork; the child (`mxc/spawn.cr`) does, between fork and
  exec, only system calls on that memory: dup2 the streams, chdir, `setsid`,
  `setrlimit` (CPU, address space), `setpriority`,
  `prctl(PR_SET_NO_NEW_PRIVS)`, `landlock_restrict_self`,
  `prctl(PR_SET_SECCOMP)`, `execve`, as the SDK's `pre_exec` does. It forks
  through the standard library's `Crystal::System::Process.fork_for_exec`
  (reopened to expose it), since `Process.new` has no pre-exec hook.
- `"auto"` runs on Bubblewrap and, where Bubblewrap cannot run and Landlock
  can, on Landlock with the SDK's "runs on Landlock instead" warning.
- Each run: output streamed per chunk, timeouts and exit kill the process
  group, `limit_exceeded` is "cpu_time" for a SIGXCPU/SIGKILL under a CPU
  limit, exit codes of signalled processes are 128 + signal.
- **Network** (`mxc/egress_proxy.cr`, `mxc/proxy_network.cr`), as mxc and
  the SDK do it on Linux. The gem's preflight asks for `slirp4netns`,
  `iptables`, `ip6tables`, `iptables-restore`, `ip6tables-restore`,
  `nsenter`, `unshare` on PATH and a usable `/dev/net/tun`, with its texts.
  On Bubblewrap a sandbox with a network gets the SDK's private network: a
  supervisor (`unshare --user --map-current-user --keep-caps`, the SDK's
  supervisor script verbatim) owns the user namespace `bwrap --userns`
  joins, starts `slirp4netns` on the sandbox's network namespace and
  installs the firewall with `iptables-restore` before `--block-fd` lets
  the command start (`--info-fd` gives it the PID); IPv6 rules are skipped,
  with the SDK's warning, only where the kernel has no IPv6. `network: true`
  is the SDK's egress `default: allow` posture: everything but slirp's
  gateway (the host's loopback), no inbound connections, and, on a host
  whose nameservers are all loopback, `/etc/resolv.conf` pointed at slirp's
  forwarder. `network allow: [...]` is the gem's filtering proxy (an HTTP
  CONNECT and absolute-URL proxy on 127.0.0.1: `host`, `host:port`,
  `*.domain`, IP literals, default ports 80 and 443, private addresses only
  when listed, `403` and `Result#blocked` for the rest, `ArgumentError` for
  malformed entries) and the SDK's proxy-only posture: the sandbox reaches
  only the proxy, at `http://10.0.2.2:PORT`, set in `HTTP_PROXY`,
  `HTTPS_PROXY`, `ALL_PROXY`, `FTP_PROXY` and their lowercase forms (the
  command's own proxy variables, `NO_PROXY` included, dropped). The SDK's
  dependency probe (versions, unshare flags, the iptables backend, the
  namespace probe), its startup and rule-install budgets, its shutdown, and
  its provider monitor (a run whose slirp4netns dies is killed and fails)
  are ported. `MXC.supports?(:network_policy)` also asks for that probe,
  as the gem asks for the SDK's `proxy_enforcement`. On Landlock every
  network is refused, by the gem's preflight and by the SDK's posture check
  with its texts. Not ported, since the gem never configures them: hostname
  proxy endpoints (the SDK's `/etc/hosts` pin), egress allow/deny rules by
  CIDR, ingress settings. The proxy's DNS lookups block the event loop for
  their duration (Crystal's `getaddrinfo` is synchronous).
- Divergences on Bubblewrap (Crystal-only): a readonly or readwrite grant
  that is a symlink on the host (a systemd-resolved `/etc/resolv.conf`,
  which code execution grants to every sandbox with a network) is mounted
  at its resolved target and the link recreated with `--symlink`, since
  bwrap refuses to mount over the link the sandbox already has through a
  broader mount (`/etc`); and when bwrap exits before a private network is
  up, the error is bwrap's own startup line, not the supervisor's report
  of a vanished sandbox (`/proc/PID/ns/net: No such file or directory`).

**Not ported from mxc**: Seatbelt (macOS) and process containers (Windows) —
elsewhere every sandbox is unsupported, saying so; `MXC.spawn`/`MXC::Process`
(interactive stdin); `MXC.backends`; macOS library grants (`libraries_of` is
recorded, as on Linux in mxc); `Result#cpu_time` (always nil: Crystal's
runtime reaps children, so their rusage cannot be read); the mxc version
check (in-tree). A Landlock group sweep after the command exits signals the
group after it is reaped, where the SDK does it just before.

**ruby_llm's Sandbox**: `Sandbox.resolve`, `name_for`, `verify`,
`constant`, `Sandbox::MXC` (the runner: fresh policy per run, run
additions, the configured backend for an `"auto"` policy on Linux,
`isolated`, `with_libraries_of`, line-by-line output scrubbed to UTF-8,
Bubblewrap remediation), and `Sandbox::Landlock.policy` are 1:1.

- "Any object answering `supported?` and `run`" is a `Sandbox::Runner`
  subclass; its optional members (`reason`, `with_libraries_of`, `readable`,
  `writable`, `network`, `directory`, `timeout`, `backend`, `limits`) answer
  nil (or itself, or `{}`) unless overridden. A Runner class given as a
  sandbox is built with `Runner.build` (`new` without arguments). Results
  include `Sandbox::Result` (`stdout`, `stderr`, `exit_code`, `timed_out?`;
  `blocked`, `cpu_time`, `limit_exceeded` default to empty/nil).
- A String names a class registered under its full name; every
  `MXC::Sandbox` and `Runner` subclass registers when it is defined.
- `MXC::Sandbox#run_command(arguments, on_chunk)` is what `run` calls and
  what a subclass that runs commands its own way overrides; an unknown option
  to `new`, an Array command, or `run` without a command do not compile.
- **For CodeExecution**: `CrystalLLM.sandbox` / `Sandbox.resolve(value,
  backend:)` give a `Runner?`; `Sandbox.verify(runner)`;
  `Sandbox.name_for(klass_or_instance_or_string)` for `escalate_to:`;
  `runner.run(*command, timeout:, readable:, writable:, denied:, directory:,
  env:, network:) { |line| }` (or the Array form with `on_line:`) returns a
  `Sandbox::Result`; `runner.with_libraries_of(paths)` (an Array: the form a
  runner overrides; `with_libraries_of(*paths)` calls it);
  `Sandbox::MXC#isolated` for installs; `runner.backend` for language
  checks; `Sandbox::DEFAULT_TIMEOUT`.
- Specs: `spec/support/fake_sandbox.cr` has `FakeSandbox` (records runs,
  scripted results) and `SandboxBackend` (`CRYSTAL_LLM_SANDBOX_BACKEND`,
  default bubblewrap; `SandboxBackend.require!` marks an example pending with
  the reason where the backend cannot run, or fails it with
  `CRYSTAL_LLM_REQUIRE_SANDBOX=true`). The specs that start sandboxes run on
  the host's kernel; spec binaries run inside `unshare -rn` (`script/spec`)
  work too. `SandboxBackend.require!(network)` (true, or `{allow: [...]}`)
  also checks that network and the SDK's dependency probe;
  `spec/mxc_network_spec.cr` reaches servers on the spec namespace's own
  addresses, which slirp4netns connects to from that namespace.

### Code execution

Upstream: `code_execution` + `code_execution/{bridge,client,description,input_names,language,node_installation,packages,program,program_call,ruby_installation,tool_calling,workspace}`,
`chat/code_tools`,
`Chat#with_code_execution` / `#code_execution` and their wiring (the
`run_code` tool among `tools`, `CodeExecution.for_model` in the request view,
`CodeExecution.describer` for attachments a provider refuses, escalation
approvals spent once, `ToolCallState.remembered_identity` refusing to
remember a `run_code` call, the skill loader told code can run, a copy of
the chat getting its own tool), the `code_execution.crystal_llm` event, and
a usage row with operation `code_execution` (provider `sandbox`, the sandbox
class as model, `code_execution_seconds` in `server_tool_use`, priced at 0).

```crystal
chat.with_code_execution(gems: %w[prawn], escalate_to: [WorkspaceSandbox], mounts: {"templates" => "app/templates"})
chat.code_execution.as(CrystalLLM::CodeExecution::Options).languages # => ["ruby", "shell"]
chat.tools["run_code"].as(CrystalLLM::CodeExecution).summary("workspace")
chat.with_code_execution(tools: true)               # code calls the chat's tools: tools.stock(sku: "a")
chat.with_code_execution(tools: true, native: true) # the same, on the provider's servers
```

- **Options are a `CodeExecution::Options`** (ruby_llm: a frozen Hash):
  keywords or a Hash go in, `CodeExecution.options(enabled, **options)`
  checks them with upstream's messages, and `Options#keys`, getters, and
  `to_h` (the data options as JSON; `sandbox`, `escalate_to`, and a
  `mounts` Proc are objects and are left out) come out.
  `with_code_execution(options)` takes one back, as a copy of the chat and
  an Agent need. Languages and every option name are Strings. A sandbox may
  be any `Sandbox::Value` or a Proc returning one; mounts a Hash (String or
  Path directories) or a Proc returning one.
- **`execute(code, language, sandbox, reason, files, tool_call)`** is typed;
  the schema the model sees is upstream's, from `parameters_schema`. A
  result is the report String, or an `Array(Attachment | JSON::Any)` with
  the report first; refusals are `{"error" => ...}`.
- **Language checks are remembered per sandbox through a WeakRef** (a class
  by its name; a sandbox instance a Proc returns by the tool, standing for
  its Proc), where ruby_llm uses `ObjectSpace::WeakMap`. Every Crystal class
  has a name, so every run has a usage entry.
- **The Ruby is the one the PATH finds** (`RubyInstallation::Info.query`,
  asked once), as Node.js is: a Crystal application runs on no Ruby of its
  own. Its RbConfig and Gem settings, the gem stubs (read from each
  gemspec's `# stub:` line or its file name), and the default and bundled
  gems decide what is mounted and what is hidden, as upstream. Without a
  Ruby on the PATH nothing is mounted and the Ruby check fails in the
  sandbox, so the tool leaves Ruby out.
- **Package installs** run as upstream: in `Sandbox::MXC#isolated`, asking
  for `network: {allow: REGISTRIES[kind]}`. A sandbox that cannot give a
  host allow-list refuses the run with its UnsupportedError, which reaches
  the caller, as ruby_llm's Landlock backend does; on such a backend,
  declared `gems:`/`python:`/`npm:` cannot be installed, and prebuilt ones
  (`gem_home:`, `virtualenv:`, `node_modules:`) are mounted instead. The npm
  cache key uses Crystal's target triple for RUBY_PLATFORM. The mxc_spec
  install example is pending: the specs never reach the network.
- **Workspace**: output files are opened with `open(2)` and `O_NOFOLLOW`
  (an `IO::FileDescriptor`); `keep` copies them to temporary files unlinked
  once written, so their bytes live as long as the open file, as a Ruby
  Tempfile's do. The walk of the run directory is Find.find's.
- **Progress** lines go to the listener of the fiber that started the run,
  whichever fiber the sandbox reads output in.
- **Code that calls the chat's tools** (`tools:`): a `Program` runs the
  sandbox in a fiber of its own and the calls in the fiber of the `run_code`
  call, or in fibers beside it (`ToolConcurrency.open`). Nothing kills a
  fiber, so where upstream kills the sandbox's thread, its cancellation
  checkpoint (`Support::Cancellation.check`) starts to raise. The in-tree
  sandboxes check it while a command runs and kill the command, so they also
  stop when a chat is cancelled; a `Sandbox::Runner` that never checks it
  is waited for until its run ends. The program's environment variables are
  `CRYSTAL_LLM_TOOLS_{REQUESTS,REPLIES,SEED}`.
- **`tools:`** takes a Bool or an Array (or Tuple) of Tools, Tool or Agent
  classes, and names. `Tool#approval_free?` finds at compile time whether a
  tool overrides `requires_approval?`, where upstream asks for the method's
  owner.
- `Sandbox.resolve` does not call itself for a class name, and its
  catch-all takes an `MXC::Sandbox` subclass held in a union: in the
  recursive form the compiler drops the MXC runner from the type, and it does
  not match the virtual metaclass to the `Value` restriction.
- `CodeExecution.mount_name` refuses `skills/...` by comparing with
  `Skill::Loader::MOUNT`, as upstream.
- Spec seams: `CodeExecution.max_output`, `.max_files`, `.max_model_text`,
  `Program.max_calls`, `.diverged`, `Packages.resolver_config_path`
  (class properties; the constants keep upstream's values),
  `Workspace.store_roots`, `CodeExecution#sandbox_class`.
  `spec/support/code_execution_helpers.cr` (`CodeExecutionSpec`) builds
  chats on the scripted provider with a given sandbox, records events, and
  reads reports; `UnsandboxedRunner` runs commands for real with no sandbox. A `rescue_from` on CodeExecution or Tool would apply to the
  whole suite, so those two examples are not ported.

### MCP and tasks

Upstream: `mcp` and all of `mcp/` (client, collection, content, error, http,
stdio, listener, outages, param_headers, prompt, resource, resource_template,
result, session_expired, apps, input_request, input_required_error,
insufficient_scope_error, task, task_error, tool, skill, event, event_type,
event_page, event_subscription, event_delivery,
oauth + `oauth/{authorization,grant,key,memory_store,proofs,registration}`),
`task`, the Task support in Tool (`Tool#resume`, `Tool#task`, the "task"
branch of `resume_call`, Task and `MCP::Result` in `ToolResult`), the Chat
integration (`with_mcp`, `mcp`, MCP tools in `tools` and `deferred_tools`, MCP
prompts in `ask`, outage notes, `check_requested_tool_choice`, `pending_tasks`,
cancelling and resuming tasks, `Message#mcp_result`), `Context#mcp`, and
`CrystalLLM.mcp`. `mcp/transport.cr` (the contract ruby_llm duck-types) and
`mcp/process_group.cr` are Crystal-only.

**Declaring a server** reads as in ruby_llm, with types where Crystal needs them:

```crystal
class Linear < CrystalLLM::MCP
  url "https://mcp.linear.app/mcp"
  inputs user : User
  bearer_token { user.try(&.linear_token) }
  header("X-Account") { user.try(&.account_id).to_s }
  env "NODE_ENV": "production"            # env keys are quoted
  tool :search_issues, as: :find, fixed_arguments: {team: -> { user.try(&.team).to_s }}
  tool :read_file, wrap: :extract_text     # def extract_text(result, arguments)
  requires_approval if: :destructive?
  after_change { |change| Cache.clear if change == "tools" }
  rescue_from CrystalLLM::MCP::Error { |error| {error: error.message} }
end

linear = Linear.new(user: current_user, context: ctx)
linear.list_issues(query: "bug") # method_missing -> linear.call(:list_issues, query: "bug")
chat.with_mcp(linear, Files, defer: true)
```

- **Settings are macros and class methods** that write `Klass.settings` (an
  `MCP::Settings`, copied to a subclass when it is defined). A block, a Proc
  literal, or a Symbol method name given as a setting becomes an instance
  method of the class, so it runs on the instance as `instance_exec` / `send`
  make it in Ruby (`Setting(T)` resolves it). Values given as anything else
  are used as they are; a Proc held in a variable is called without the
  instance. Readers live on `settings` (`Linear.settings.url`).
- ruby_llm's `MCP.tool_declarations` and `MCP.callbacks(name)` (internal
  class state) are fields of the macro-built `MCP::Settings`: `named_tools` /
  `added_tools` hold the `tool` declarations, and `after_progress`,
  `after_change`, and `before_input_request` the callbacks, each a list of
  Procs taking the instance.
- **Inputs are typed** (`inputs user : User`, read as a nilable getter); one
  declared by name alone reads as the union of every input type. `new` takes
  them as keywords (`**inputs`) and raises ArgumentError for an unknown one.
- **`MCP.define(**)` returns settings** (`MCP::Definition`), whose
  `new(context:)` builds an `MCP::Inline`, where ruby_llm builds an anonymous
  class; `CrystalLLM.mcp(**)` and `Context#mcp` return that `MCP::Inline`.
  `Chat#with_mcp` and the collection take an MCP, an MCP class, or a
  definition.
- **A compiler bug (Crystal 1.21)**: a `Transport` subclass whose `request`
  never uses its captured `&on_notification` block can crash codegen
  (`Missing hash key: "__arg4"`). `Client#exchange` passes a prebuilt Proc,
  which avoids it for the transports here; a custom transport should name the
  block (call it, even conditionally).
- **Symbols as data are Strings**: changes given to `after_change` ("tools",
  "prompts", "resources" | `MCP::Resource` | `MCP::Task`, the `MCP::Change`
  union), input request kinds ("form", "url"), log levels, task statuses,
  tool visibility, OAuth grants, and OAuth recoveries ("nonce", "token").
- **`wrap:` and `Tool#resume` receive the arguments as a Hash**:
  `def extract_text(result : MCP::Result, arguments : Hash(String, JSON::Any))`,
  `def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))`.
- **Server tools are methods** through `macro method_missing`; a name that
  is not a server tool raises ArgumentError (ruby_llm: NoMethodError), and so
  does `chat.mcp.unknown` (KeyError).
- **Transports** subclass `MCP::Transport` (`request`, `notify`, `cancel`,
  `close`; optional `listen` and `session`). Messages are
  `Hash(String, JSON::Any)` with String keys. Inside the MCP namespace
  `HTTP` and `Transport` are `MCP::HTTP` and `MCP::Transport`: write
  `::HTTP::Headers` and `CrystalLLM::Transport::...`.
- **Streamable HTTP** runs on `Transport::Connection.basic`. Faraday's errors
  are the transport's: a failed status is `Transport::HTTPError`, a broken
  connection `IO::Error` or `OpenSSL::Error`, a timeout `IO::TimeoutError`.
  Request options have `on_open` (Crystal-only), which hands over the
  socket so a listener can close its stream.
- **Fibers, not threads.** The Listener runs in a fiber; stopping marks the run
  stopped (its cancellation checkpoint raises) and closes the streams the
  transport keeps open for it (`Client#interrupt`), where ruby_llm raises
  CancelledError into the thread. Callbacks run to their end. There is no
  Rails executor and no fork to follow.
- **`listen`'s block** is a captured `Change ->` that runs after the
  `after_change` callbacks. `concurrency:` is "fibers" (the default, for
  ruby_llm's threads and fibers alike) or `false`, which listens in the caller
  until the block calls `close` or the caller is cancelled. While it does,
  `close` and `listen` from another fiber raise MCP::Error.
- **Events**: `EventType#delivery` and `EventDelivery#kind` are Strings
  ("poll", "webhook"; "event", "verification", "gap", "terminated"). `ttl:
  Float64::INFINITY` asks for a subscription that never expires.
  `EventDelivery.new` takes `HTTP::Headers`, a Hash in any letter case, or an
  object answering `[]?`.
- **`HTTP::Options`** is what one operation's requests share: its grant, its
  session, and its subscription (ruby_llm passes a Hash).
- **Outages**: a 429 sits the server out for the credentials it limited, any
  other outage for everyone. A directory, PATH, or environment value read at
  run time keeps the outage to its object.
- **`MCP::TaskError`** is how a task that failed or was cancelled raises. The
  chat keeps the ended task with its call, so the next run gives the model
  the failure.
- **stdio** reads the child's stdout in a fiber of its own and routes each
  message (to a subscription, to the server-request answerer, or to the
  request that waits). On Unix the server leads a process group of its own
  (`mcp/process_group.cr`, since Crystal's `Process` has no option for one),
  so stopping reaches the children it started.
- **OAuth** signs with the jwt shard on openssl_ext keys (RSA, and EC on
  P-256/P-384/P-521). The credential store is an
  `MCP::OAuth::CredentialStore` (`read`, `write(key, data, owner:)`,
  `delete`, overridable `synchronize(key) { }`), set as
  `Configuration#mcp_credential_store`. The owner is the String the store
  keys credentials by (`to_gid` when it has one, `to_s`). `MCP#authorize`
  takes a `Hash(String, String)`, `URI::Params`, a NamedTuple, or keywords.
  *identity_provider* values may be Proc literals or method names; the Hash as
  a whole is given, not read.
- **Tasks**: `Task#status` is a String; `Task.new(status: :working, data:)`,
  `Task.load(state)`, `to_h`. `Chat::ToolOutcome` leaves Task out: a Task a tool
  returns pauses its call (`pause_tool_call(tool_call, task.to_h)`).
- Names that say `ruby_llm` upstream say `crystal_llm`: the client info name,
  the `mcp_unreachable.crystal_llm` event; `mcp_client_name` defaults to
  "CrystalLLM".
- **Specs**: `spec/fixtures/mcp/server.cr` is the fixture server (a port of
  upstream's `server.rb`), built once per run by `MCPSpec.server`
  (`spec/support/mcp_helpers.cr`); `MCPStreams::Server` is the loopback
  Streamable HTTP server.

**What Agent uses from MCP and Task**: `Chat#with_mcp(*servers, defer:)`,
`Chat#mcp`, `Chat#pending_tasks`. See "Agent".

### Agent

Upstream: `agent`, `agent/{callbacks,context_budget,join_callbacks,model_options,ownership,tool_conversion}`,
`agent_tool`, and the Crystal-only `agent/declarations` (what a class
declares) and `agent/chat_record` (the persisted-chat contract). An agent
reads as in ruby_llm:

```crystal
class SupportAgent < CrystalLLM::Agent
  model "gpt-6-luna", provider: :openai
  inputs workspace : Workspace, tier : String
  instructions { "You are helping #{workspace.name}" }
  tools SearchDocs, LookupAccount, defer: -> { tier == "pro" }
  mcp { [Linear.new(user: workspace.owner)] }
  owner { workspace.account }
  file_store -> { "tmp/chats/#{workspace.id}" }
  after_message :log_reply, if: -> { tier == "pro" }
  rescue_from CrystalLLM::RateLimitError, with: :busy

  private def busy
    CrystalLLM::Message.new(role: :assistant, content: "Try again in a minute.")
  end
end

SupportAgent.chat(workspace: ws, tier: "pro") # a configured Chat
SupportAgent.new(workspace: ws).ask("Hi")    # an agent wrapping one
chat.with_tools(SupportAgent.to_tool(workspace: ws))
```

- **Blocks become methods.** Every declaration that takes a block or a
  `-> { }` literal (`model`, `tools`/`mcp` and their `defer:`,
  `tool_options`, `provider_tools`, `instructions` and its locals,
  `end_user`, `owner`, `caching`, `provider_options`, `headers`, `schema`,
  `context`, `context_budget`, the `file_store` store, `code_execution`'s
  `mounts:`, the callback macros and their `if:`/`unless:`) is a macro that
  turns it into an instance method of the class (`__agent_block_<n>`), and
  the declaration holds an `Agent::Deferred(T)` that runs it on an agent.
  ruby_llm's runtime object (`chat`, `prompt`, the inputs) is the agent
  itself: the one being built (`Agent.new`), or one bound to the chat with
  `allocate`, without `initialize`, as ruby_llm binds one for handlers and
  callbacks (`Agent.chat`, `Agent.find`, `create`). Blocks therefore also see
  the agent's own methods. A Proc held in a variable is called without the
  agent. The `model` and `context` blocks run before the chat exists:
  reading `chat` there raises, except in a `context` block run for a
  record, whose `record` and `chat` it can read.
- Called on a class in a variable (`klass.tools(Weather)`), the declarations
  are class methods taking values only; with a Path receiver
  (`SupportAgent.tools`) or in the class body they are the macros, and
  without arguments the macros read the declaration back. Value-only
  declarations are plain class methods: `temperature`, `max_output_tokens`,
  `thinking`, `compaction`, `citations`, `skills`, `fallbacks`,
  `description`, `around_join` (a captured block that does not run on the
  agent, as upstream).
- **Declarations are copied to a subclass when it is defined**
  (`Agent::Declarations#inherit`), as ruby_llm's `inherited` copies its
  instance variables; instructions fall back to the nearest ancestor's.
  `rescue_from` handlers are compile-time (`Support::Rescuable`), so a
  subclass sees handlers its parent declares later, as upstream.
- **Inputs are typed** (`inputs workspace : Workspace`); a bare name is a
  `JSON::Any` input. Each is optional, as upstream; reading one that was not
  given raises ArgumentError (ruby_llm: NoMethodError). An input named like
  a method the agent has keeps the method (ruby_llm keeps its delegated
  readers). A keyword to `chat`, `new`, `create`, `find`, or `to_tool` that
  is neither an input nor a chat option (`model`, `provider`, `protocol`,
  `assume_model_exists`, `context`) does not compile; `new(inputs:)` takes a
  NamedTuple.
- **Prompts** are the compile-time ECR templates of `Prompt`:
  `<agent_path>/<name>.txt.ecr` (`Support::BillingAgent` ->
  `support/billing_agent`), rendered by the `prompt "name", **locals` macro
  inside a block, and the conventional `instructions` prompt when the class
  declares no instructions. Their locals are `chat` and the inputs the
  template's text names (so an input it never mentions need not be given),
  plus explicit ones.
- **Values**: Symbols become Strings (`tool_options choice: :required`
  reads back `"required"`), option Hashes `Hash(String, JSON::Any)`, chat
  options `Hash(String, Agent::ChatOption)`. A Schema class given to
  `schema` is instantiated there. `Agent#chat` is the Chat; for a persisted
  record it is the record's `to_llm`, and `Agent#record` the record.
- **Delegation**: the Chat API is delegated with `delegate` (setters return
  the Chat); the callback setters, `each`, and the operations are explicit.
  `ask`, `say`, `ask_later`, `complete`, `generate`, `run_tools`, `step`,
  `count_tokens`, and `compact` run through `chat.rescuing_with(agent)`, on
  the record when the agent is bound to one (see the record handle), as
  ruby_llm's agent runs them on its record. The streaming forms take a
  `&block : CrystalLLM::Chunk ->` (spelled out: the Agent includes
  `Enumerable`, whose `Chunk` a bare `Chunk` would name). A
  handler's value stands in only when it is a Message (or nil where the
  operation returns `Message?`); `ask_later` and `run_tools` return the chat
  once a handler dealt with the error; otherwise the exception is raised
  again (`Agent#rescue_with_handler : Message?`, the `Chat::Rescuable::Rescuer`
  contract).
- **Callbacks** are compiled: a method name, both a name and a block,
  neither, or an option besides `if:`/`unless:` are compile errors where
  ruby_llm raises ArgumentError. A named method receives the callback's
  arguments when it takes any; a block's parameters are the callback's;
  `around_tool_call`'s run is a Proc argument (a method yields to run it, or
  takes it second). Receivers are kept per agent class name in
  `Chat#agent_callback_receivers`, so wrapping a configured chat again moves
  its callbacks to the new agent.
- **Persistence seams**: `chat_class` (a class or its name, resolved at
  compile time) whose records include `Agent::ChatRecord` (`to_llm`,
  `persisted?`, `model_id`, `provider`, `protocol`/`protocol=`,
  `assume_model_exists=`, `with_instructions(..., persist:)`,
  `system_instructions_persisted?`, optionally `with_context` and
  `context`) and whose class answers `create`/`create!(model:, provider:,
  protocol:, assume_model_exists:)`, optionally with `context:`, and
  `find(id)`. A `context:` given to `Agent.create` for a class that takes
  none raises ArgumentError. When `create` also takes a block, which gets
  the record before it is saved, and the record answers `defer_context` and
  `discard_deferred_context`, the agent's context applies before the record
  resolves its model, once it is valid, as upstream; other classes get it
  once the record is created (`Agent::ChatRecord` describes the contract). `create`, `create!`, `find`, and
  `sync_instructions` follow upstream (instructions persisted unless
  `persist: false`, not rewritten when already persisted, the declared
  model's options applied only to a record on that model). The rest of the
  configuration is applied to `record.to_llm`, except a `file_store`
  declaration without a store: a record that answers `with_file_store`
  without a store (`with_file_store(*, inline_limit:, tools:)`, read at
  compile time like its operations) is given the declaration through it,
  so the chat gets the record's own store, as ruby_llm's agent calls its
  record's `with_file_store`; any other record's chat gets a new
  `FileStore::Memory`. `chat_model` is the deprecated alias.
- **The record handle.** The agent never stores or calls a value typed
  `ChatRecord`: when several classes that share a parent include it (Marten
  models under `Marten::DB::Model`), a stored `ChatRecord?` merges into the
  parent's virtual type and each call is looked up on every model, which
  does not compile. It holds an `Agent::RecordHandle` instead: procs over
  the record built where its class is known (`RecordHandle.for(record)`,
  called by `ChatClass.for` for `create`/`find`, by `Agent.new(chat:)`, and
  by `sync_instructions`), answering the contract's methods plus
  `takes_context?`, `with_context(context)` (a no-op for a record without
  one), and `record : ChatRecord`. The handle also answers the chat
  operations (`ask`, `say`, `ask_later`, `complete`, `generate`,
  `run_tools`, `step`, `compact`, `count_tokens`, with Agent's arguments
  and streaming forms): each form the record's class (or an ancestor)
  defines, read at compile time, runs on the record, so it persists what it
  runs; `ask`, `say`, and `ask_later` count only with a `with:` parameter.
  The other forms run on `to_llm`. So do `waiting?`, `pending_questions`,
  `answer`, `decline`, and `approve` for a record that does not define them;
  one that does is asked by the agent and by `UIStream`, and saves the
  decisions. Attachments reach the record as a
  `QueuedMessage::Attachments` (what `with:` was given, kept unread). A
  record's `ask`, `say`, `generate`, or `compact` that returns nil (a
  record leaving a run to another process) raises `Agent::NoReply`, since
  the Agent's return a Message. `Agent.create`, `create!`, `find`,
  `sync_instructions`, and `Agent#record` (`ChatRecord?`) still return the
  record itself, typed as the contract: cast it to its class before calling
  its methods. `Agent#record_handle` gives the handle. The handle's
  `record` is not a `Reference` getter, because Crystal does not allow
  `Reference` as a stored type. `Agent.new(chat:)` also takes a handle;
  give it a record of its own class (or the non-nilable `ChatRecord` that
  `create` returns), not a `ChatRecord?`.
- **AgentTool**: one AgentTool instance stands for the Tool class ruby_llm
  builds per agent and given inputs (`agent_class`, `input_parameters`,
  `name`, `description`, `parameters_schema` are the instance's);
  `execute(task : String, inputs : Tool::Rest)`. An input the model gives
  is converted to its declared type; a type JSON cannot give, or a value of
  the wrong type, is an "Invalid tool arguments" result.
- `Chat#with_mcp` and `Chat#with_tool_options` cannot take a value that may
  be an instance or a class (a union with a metaclass): the agent hands them
  one kind at a time.

**For Evaluation**: `Klass.chat(**inputs_and_options) : Chat`,
`Klass.new(chat: nil, inputs: nil, persist_instructions: true, **kw)`,
`agent.ask(input) : Message` (and the other operations), `agent.chat`,
`agent.messages`, `Klass.name`, `Klass.description`, `Klass.input_names`,
`Klass.chat_kwargs` (the declared model options), `Klass.declarations`; an
Agent class is an `Agent.class` value whose `new` takes keywords only.

### Local agents, Copilot, and ChatGPT

- `Provider::LocalAgent` (Antigravity, Claude Code, Codex) and Copilot with a
  local profile speak `Protocols::ACP`, one process and session per step.
  ruby_llm duck-types what a protocol asks of its provider; here the provider
  includes `Provider::ACPHost` or `Protocols::Copilot::Host`.
- `Support::ProcessGroup` replaces `Open3.popen2(unsetenv_others: true,
  pgroup: true)`: it forks through the hook in `mxc/spawn.cr` and stops the
  whole group with one signal. Closing its pipes ends the exchange, so the
  deadline is a fiber that stops the group. A callback that never yields to
  the scheduler is timed out when it returns.
- Specs put the fixture agent (`spec/fixtures/acp/agent.cr`, built once) or a
  shell script on the PATH under the agent's command name. A shell adds to the
  environment, so the fixture, which checks it, is a symlink and not a script.
- The names agents see say `crystalllm` and `crystal_llm_0` for ruby_llm's
  `rubyllm` and `ruby_llm_0`.

### UI streams

- A `UIStream` is a Rack body in ruby_llm. Here `write_to(io)` writes and
  flushes each event, and sets the `headers` of an `HTTP::Server::Response`
  first; `each` yields the same Strings. There is no Enumerator form.
- The event format is ruby_llm's, name for name. `UIStream.messages` returns
  `Hash(String, JSON::Any)` objects.
- A record gives a page the ids of its rows when it answers `messages` and
  each item answers `id` and `to_llm`; otherwise a message is
  `message-<index>`.
- A stream over a record reaches it through its `Agent::RecordHandle`, so
  its questions, the person's answers, and whether it waits are the
  record's, as upstream. A record that leaves the run to another process
  (`Agent::NoReply`, or `waiting?` with nothing to answer) ends the stream
  with the message that another request answers the chat.

### Skills

Upstream: `skill`, `skill/loader`, `Chat#with_skills` / `#skills`, the skill
listing (a system message before the first other message of each request),
the `load_skill` tool among `Chat#tools`, the Agent `skills` declaration,
and the skill attributes of OpenTelemetry.

- `Skill#path` is the absolute path as a String; a folder may be given as a
  String or a `Path`. `Skill.roots` is an `Array(String)` read when skills
  are looked up (append with `<<`), its first entry `app/skills` under the
  working directory; ruby_llm's Rails root is not consulted.
- Selections (`with_skills` arguments) are `Skill::Entry` values (`Skill`,
  Symbol for a folder under the roots, String or `Path` for a folder) or
  `true`/`false`; true, false, or nil inside an Array raise ArgumentError
  when the selection is read (ruby_llm: when it is resolved).
- Front matter is read with the standard library's YAML: a `metadata`
  value reads as Ruby's `to_s` gives it (a date as "2026-01-31").
- Names are NFKC-normalized and checked with Unicode letters, marks, and
  digits, as Ruby's `[[:alnum:]]`.
- `Skill::Loader.resource_name(skill, file)` takes the file as a String or
  the call's `JSON::Any` argument.
- `MCP::Skill` is a Skill an MCP server serves: its `path` is nil, so it is
  never mounted for code execution, and `provenance` names its server.
  `Loader#served_header` finds the header its results start with, which the
  chat keeps whole when it cuts or spills a result, and
  `Loader#served_loaded?(messages)` reads that header back to gate `run_code`.

### Judge

Upstream: `judge`, `judge/{builder,data,question}`, `CrystalLLM.judge`, and
`Context#judge`. A Judge class reads as in ruby_llm:

```crystal
class TicketTriage < CrystalLLM::Judge
  inputs teams : Array(String)  # typed; `inputs :ticket` is a JSON::Any input
  model "jev-latest", provider: :typesafe
  probability :urgent, "Does this need attention today?" do
    yes "An explicit deadline today"
    no "No deadline or a later deadline"
  end
  choice :team, "Which team?", -> { teams.to_h { |team| {team, "The #{team} team"} } }
  score :frustration, "How frustrated?", ["Calm", "Frustrated", "Angry"]
end

TicketTriage.judge("Refund me today", teams: %w[billing support]).urgent.probability
TicketTriage.judge(teams: %w[billing]) { message "Hi"; customer { plan "Pro" } }
CrystalLLM.judge("Help", questions: {urgent: {type: :probability, instructions: "Urgent?"}})
```

- **Declarations are macros** (`model`, `provider_options`, `inputs`,
  `probability`, `choice`, `score`): a block, or a `-> { }` literal given as
  a value, becomes a `Judge::Data::Deferred` that runs when a judgment
  resolves it, once per judgment, with `Judge::Builder` as its receiver
  (`with ... yield`). Called on a class in a variable they are methods that
  take values only. A field is declared through the builder's
  `method_missing`; a call without arguments naming a public method of the
  judge (an input) reads it, as upstream; the top-level methods a field may
  be named after (`system`, `puts`, `sleep`, ...) are declared on the builder
  so they are fields, not calls. Crystal keywords as fields go in a Hash.
- **Inputs** are getters, typed (`inputs teams : Array(Team)`) or `JSON::Any`
  (`inputs :ticket`, converted with `Support::JSONValue.any`). Each also has a
  class-level reader that reads the judge being resolved
  (`Judge::RESOLVING`, a FiberLocal), so a nested `-> { }` inside a block,
  which `with` does not reach, still sees them. A missing, unknown, or
  conflicting input does not compile (ruby_llm raises ArgumentError).
- **Data** (`Judge::Data`): a copy is a `JSON::Any` (Symbols become Strings,
  `true`/`false` keys "true"/"false", integers `Int64`; non-finite floats,
  non-JSON values, other key types, and duplicate keys raise ArgumentError as
  upstream), or a `Deferred` while a Proc waits in it. `Data.resolve(value,
  judge)` is ruby_llm's `copy(value, &resolver)`; `Data.resolved` raises for
  what still waits. `Score` copies its levels with it.
- **Questions** (`Judge::Question`): name and type are Strings,
  instructions and criteria `Data::Value`; `instructions_data` /
  `criteria_data` give them resolved, as the decisions protocols read them.
  A choice whose options a Hash names with `true`/`false` keys is refused
  when the question is built from that Hash; one a Proc returns arrives with
  "true"/"false" option names.
- **Typed readers.** A `Judgment` answer is the union `Probability | Choice
  | Score`, so each judge class has its own `Judgment` subclass
  (`TicketTriage::Judgment`, a subclass of its parent judge's; the root is
  `Judge::Judgment`), and a judge's judgments are one. `probability`,
  `choice`, and `score` record each name, and once the program is read
  (`macro finished`) each becomes a typed reader there (`urgent :
  Probability`), so `.urgent.probability` reads as upstream. A redeclared
  name in a subclass is retyped. A question with no typed reader (declared
  through the method forms or inside a block such as a spec's `it`, passed
  as `questions:`, named like a `Judgment` method such as `model`, or not a
  method name) reads through `#[]`, `#fetch`, and the untyped
  `method_missing` readers. `Judge.judge` / `Judge#judge` are still declared
  to return `CrystalLLM::Judgment`; the compiler infers the subclass.
- **Calls** take `model:`, `provider:`, `assume_model_exists:`, and
  `provider_options:` (another option does not compile), plus `questions:`,
  `with:`, `context:`, `metadata:`, `owner:`. A Symbol choice comes back a
  String.
- **Seams**: `Judgment.judge(questions:)`, `Provider#judge`, `Protocol#judge`,
  `render_judgment_payload`, and `parse_judgment_response` take
  `questions : Hash(String, Judge::Question)`, resolved.
- **For Evaluation**: `Judge.judge(input, **options)` /
  `Judge#judge(input, questions:, with:, context:, metadata:, owner:,
  model:, provider:, provider_options:)` return a `Judgment`; a block
  supplies the input; `Judge.new` builds a judge without inputs
  (`Klass.new(input: ...)` with them); `Judge.question_definitions` and
  `Judge::Question.from_h(name, definition)` describe questions.
- Specs: `spec/support/judge_helpers.cr` (`JudgeSpec.questions(json)`)
  builds the questions a protocol spec hands its seams.

### Evaluations

Upstream: `evaluation`, `evaluation/{assertions,case,dataset,evaluator,evidence,
report,result,reviewer,runner,trial}`, and, for ruby_llm's `minitest` and
`rspec` integrations, `evaluation/spec` (not required by `crystal_llm.cr`).
The Crystal-only `evaluation/returned.cr` holds what `perform` returned. An
evaluation reads as in ruby_llm:

```crystal
class SupportEvaluation < CrystalLLM::Evaluation
  evaluation :grounded, "Every claim is supported by the documents in metadata"
  evaluator model: "gpt-5-mini", provider: :openai # or a Judge or Agent class, or false

  def perform(input)
    SupportAgent.new.tap(&.ask(input.as_s))
  end

  def assertions
    assert_includes tool_calls.map(&.name), "search_docs"
  end
end

report = SupportEvaluation.run(only: "unopened_return", repetitions: 3) { |trial| puts trial.status }
report.save("tmp/support.json")
```

- **Declarations are class methods** called in the class body (`dataset`,
  `evaluator`, `evaluation`, `adapt`); a subclass copies its parent's when
  it is defined, except the names it declares itself (ruby_llm's
  `@declared_names`). Classes are global, so specs use one subclass per
  scenario where ruby_llm builds an anonymous class per example.
- **`perform(input)`** receives the inputs as a `JSON::Any` copy. Inside the
  evaluation `result` and `output` have the type `perform` returns (`output`
  is the last assistant answer, a `String?`, for a Chat, Agent, Message, or
  record with `to_llm`); they are defined per subclass from
  `typeof(perform(...))`. A Trial keeps them as `Evaluation::Returned`:
  `==` compares the value, `value(T)` / `value?(T)` read it.
- **A missing `perform`** raises ArgumentError when `run` starts, as
  upstream, decided when the class compiles.
- **Assertions are CrystalLLM's own** (`Evaluation::Assertions`): Minitest's
  names, arguments, assertion counts, and messages, without a gem
  (`assert`, `refute`, `assert_equal`, `assert_nil`, `assert_empty`,
  `assert_includes`, `assert_match`, `assert_kind_of`, `assert_instance_of`,
  `assert_in_delta`, `assert_same`, `assert_raises`, the `refute_*`
  counterparts, `flunk`, `pass`). Those needing Ruby's runtime lookup
  (`assert_respond_to`, `assert_predicate`, `assert_operator`) and `skip` are
  not ported. A failure is an `Assertions::Failure`. A `JSON::Any` argument
  is compared as the value it holds (`assert_equal expected_output, output`).
- **Values**: statuses and criterion names are Strings; a criterion's value
  is `Bool | Probability | Score | Choice | Nil`; `Report#counts` is keyed by
  status; `Report#definitions` and `Trial#evidence` are `JSON::Any`;
  `expected_output` is JSON null for a case without one.
- **Cases** have two constructors: with `expected_output:` (nil included)
  and without; `Case.from_h(row)` reads a dataset row. **Datasets**: an Array
  of Cases or rows, a Hash with `cases`, a path (YAML, JSON, JSONL), a block,
  or `app/evals/<class path>` relative to the working directory
  (`Prompt.root`'s parent). YAML is read safely into JSON values: an alias,
  a tag outside the core schema, or a timestamp raises ArgumentError where
  ruby_llm raises Psych's errors. An Integer dataset key is refused as Judge
  data refuses it.
- **Evaluators** (`Evaluation::Evaluator`) take a model id, a Model, a Judge
  class, an Agent class, or nil, with typed keywords `model`, `provider`,
  `protocol`, `context`, `assume_model_exists`. A Judge or Agent class is
  used through a Proc built where its class is known; only the settings the
  evaluator has are passed, so a declared model stays. An Agent's chat gets
  `context:` through `with_context`. A Judge with declared inputs does not
  compile as an evaluator.
- **Evidence** converts by compile-time type: the result types ruby_llm
  lists (`Embedding`, `Transcription`, ...), the Structs it reads with
  `to_h` (`Rerank::Result`, `OCR::Page`) by their fields, then a type's own
  `to_h` (an Enumerable's is not used), else ArgumentError naming `adapt`.
  `adapt(Type) { |value| ... }` replaces an adapter for the same type.
- **Usage**: the Runner is an `Instrumenter` subscribed for its trial and
  tells task from evaluator usage by a `FiberLocal`. A fiber the
  application spawns counts when it carries `Support::FiberStorage` (ruby_llm
  counts child threads and fibers by inheritance).
- **Events**: `evaluation.crystal_llm` and `evaluation_trial.crystal_llm`,
  payloads with String keys; `Instrumentation::Value` holds `Time`,
  `Evaluation::Trial`, and `Evaluation::Report`.
- **Spec integration** (`require "crystal_llm/evaluation/spec"`, after
  "spec") stands for both `Evaluation::RSpec` and `Evaluation::Minitest`:

  ```crystal
  include CrystalLLM::Evaluation::Spec

  describe SupportEvaluation do
    evaluates SupportEvaluation # one example per case, "SupportEvaluation: <case>"
  end

  it "keeps the greeting format" do
    SupportEvaluation.run(only: "greeting").should be_passed # fails with the report
  end
  ```

  `evaluates(evaluation, dataset:, only:, repetitions:, id:)` lists the
  cases when the file loads (no model request) and fails an example with
  `Report#to_s`; `check(evaluation, test_case)` is one example's body.
  `be_passed` takes a Report, Trial, or Result.
- **Not ported**: the `ruby_llm:eval` rake task (`lib/tasks`), which loads
  `app/evals/**/*_evaluation.rb` at run time; a compiled program runs its
  evaluations from its own code or its specs.
- **Specs**: `spec/support/evaluation_helpers.cr`. `EvalSpec.with_reviewer_server`
  answers each reviewer request with a verdict for every criterion its schema
  requires (and task chats, embeddings, a tool call first, malformed or
  dropped replies); `EvalSpec.with_judge_server` answers judgments for the
  decision model "judge-1" (FakeOps).

### OpenTelemetry

Upstream: `open_telemetry` (`CrystalLLM::OpenTelemetry`, an `Instrumenter`
subscribed with `Support::Instrumentation.subscribe`), `open_telemetry/attributes`
(span names, kinds, and the GenAI semantic-convention attributes), and
`open_telemetry/content` (the opt-in message format). It is required by
`crystal_llm.cr`, as `RubyLLM::OpenTelemetry` is always loadable upstream.

**Integration decision: a tracer seam, no tracing dependency.** ruby_llm
traces through the opentelemetry-api gem (loaded on `enable`) and the
application's SDK. Crystal has no maintained OpenTelemetry API shard that is
separate from an SDK: `wyhaines/opentelemetry-api.cr` /
`opentelemetry-sdk.cr` and `jgaskins/opentelemetry` are SDKs with exporters
(protobuf, crystal-db, and more as dependencies), with little activity since
early 2025, and a shard cannot be an optional dependency. So the port keeps
every mapping ruby_llm makes and puts the tracing API behind the Crystal-only
`open_telemetry/api.cr`: `OpenTelemetry::TracerProvider` (`tracer(name,
version)`, `with_span(span) { }`, `current_context`, `with_current(context)
{ }`), `Tracer#start_span(name, kind:, attributes:)`, and `Span`
(`add_attributes`, `set_attribute`, `status=`, `finish`), with `SpanKind`,
`Status`, an opaque `Context`, and `AttributeValue` (`String | Bool | Int64 |
Float64 | Array(String)`). An application adapts its tracing library by
subclassing them:

```crystal
CrystalLLM::OpenTelemetry.tracer_provider = MyTracing::Provider.new # ruby_llm: the API's global provider
CrystalLLM::OpenTelemetry.enable(content: false)
```

- `tracer_provider` nil (the default) traces nothing, as the API does with no
  SDK; there is no LoadError to raise. The tracer scope is "crystal_llm", and
  operation names ruby_llm prefixes `ruby_llm.` (`code_execution`,
  `workflow_step`, their attributes) say `crystal_llm.`.
- The adapter owns the current span per fiber. `capture_context` returns a
  closure over `current_context` + `with_current`, which tool concurrency
  carries into the fibers it spawns; a fiber the application spawns is the
  application's to carry.
- Everything ruby_llm keeps out of spans stays out: exception messages
  (only `error.type`, the class name), attachment bytes (described by type,
  MIME type, and file id, credential-free URL, or filename), metadata,
  provider options. A failure inside the tracer is logged as
  `OpenTelemetry instrumentation failed (<class>)` and never reaches the
  operation; the span is finished even when recording its response fails.
- `Tool::HaltSignal` (ruby_llm's `throw`) passes through without marking the
  span failed; any other exception, `CancelledError` included, sets
  `error.type` and the error status.
- Skill: an `execute_tool` span of a `load_skill` call names the skill
  (`gen_ai.skill.name`, and in its name) when the chat has it, and with
  content the file it reads (`gen_ai.skill.resource.name`), as upstream.
- **Ready providers** (`open_telemetry/providers.cr`, Crystal-only):
  `NoopTracerProvider` records nothing, as the API does without an SDK;
  `InMemoryTracerProvider` plays the SDK with an `InMemorySpanExporter`: it
  keeps each finished span (`spans` / `finished_spans`, `reset`) with its
  name, kind, attributes, status, scope and version, `parent` /
  `parent_span_id`, and timestamps, and has `in_span(name) { }` and
  `current_span`. Its active span is per fiber in a Hash of its own (not a
  `FiberLocal`), so only `capture_context` carries it across fibers.
- Specs: `spec/support/open_telemetry.cr` (`OTelSpec::Provider`) is an
  `InMemoryTracerProvider` with the sampling and failure switches the specs
  flip.

### Test helper

`src/crystal_llm/test_helper.cr` is ruby_llm's "Tests Without a Provider": an
application requires it from its spec helper, after "spec", scripts what every
operation returns, and asserts what was requested.

```crystal
require "spec"
require "crystal_llm/test_helper"
include CrystalLLM::TestHelper # registers Spec.before_each and after_each hooks

stub_replies "Hello there", cost: 0.01
stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."
stub_replies CrystalLLM::ServerError.new("down")
stub_replies "A long reply", interval: 0.1 # seconds, or a Time::Span
stub_embed [0.1, 0.2]                      # one stub per operation
stub_judge urgent: 0.9, department: :billing
prevent_stray_requests                     # StrayRequestError for what nothing stubs
assert_llm_requested :embed, input: /Crystal/, dimensions: 512
llm_requests.last.options["schema"]
```

- It is not required by `crystal_llm.cr` (ruby_llm's loader ignores it too):
  requiring it changes `Provider`. Crystal has no `prepend`, so
  `provider.cr` has a seam, `Provider.interceptor` (a
  `Provider::Interceptor`, nil by default), and the file installs
  `TestHelper::StubbedProvider` there. While a script is active,
  `Provider#initialize` skips `ensure_configured!`, and each operation
  returns what the interceptor's method of its name returns before
  resolving a protocol (nil asks the provider). A new option of a stubbed
  operation is added to its interceptor call too, or `llm_requests` lacks it.
  Redefining the methods with `previous_def` fails to compile for
  subclasses with defaulted instance variables (Bedrock) or outside
  `CrystalLLM` (spec providers), hence the seam. As with ruby_llm's
  prepended module, a subclass's own `initialize` or operation runs first
  and reaches the stub through `super`; one that never calls `super` is not
  stubbed. Read and write the hook as `Provider.interceptor`: each subclass
  has its own copy of a class variable. `Transport::Connection` has no such
  subclasses, so the stray-request guards do use `previous_def`.
- `include` runs a `macro included` hook that registers the hooks (ruby_llm's
  `included` RSpec ones); the methods can also be called on the module
  (`CrystalLLM::TestHelper.stub_replies`). There is no Minitest.
- The script is shared across fibers and threads (a Mutex), results come in
  order and the last repeats, a String streams word by word to `on_chunk`,
  and each reply reports one input and one output token and `cost:`.
- `TestHelper::Recorded` (Crystal-only) holds a request's input and options
  with their types; it compares as the value it holds. Matchers go through
  `===`, but a Proc or a Range only sees a value of the type it takes. Keep
  each matcher's own type on the way there: `NamedTuple#each` gives all of
  them their union, which does not compile against every value.
- `StrayRequestError` is an Exception that is no `CrystalLLM::Error`. Unlike
  ruby_llm's, a bare `rescue` catches it.
- The stubs take at least one result (typed splats).

## History

- **1.x.** The first port tracked ruby_llm 1.15.0 and then 1.16.0 (CrystalLLM
  1.16.0). It used the `crest` HTTP client shard and the `awscr-signer` shard
  for Bedrock's SigV4, and an explicit `param` macro for tool parameters.
- **2.x.** ruby_llm 2.0 rewrote the architecture into `providers/`,
  `protocols/`, and `transport/`, so the port was redone file by file against
  the v2.2.3 tag rather than patched forward. Neither `crest` nor
  `awscr-signer` is a dependency any more: the transport runs on the standard
  library and SigV4 is upstream's own implementation.
- **2.3.0.** Patched forward from 2.2.3, file by file from the diff of the two
  tags. Every ported file now carries `@ ruby_llm 2.3.0`. Every upstream
  example without a same-named one here (1,662) was then checked against the
  port: 1,077 were covered under another name, 347 were added, and 238 have
  no counterpart in Crystal (Faraday, Async, threads, Rails, Windows, gems
  that may be missing, calls that do not compile).
