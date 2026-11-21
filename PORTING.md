# Porting CrystalLLM from ruby_llm

CrystalLLM is a **faithful, version-tracking port** of [ruby_llm](https://github.com/crmne/ruby_llm)
(by Carmine Paolino). The goal: the same public API and names, so ruby_llm's docs
work after a mechanical `RubyLLM → CrystalLLM` swap plus type annotations.

## Upstream reference

- Last complete port: **ruby_llm v1.16.0**. A re-port to **v2.2.3** is in progress
  (see the next section).
- Read-only clone for reference: `../ruby_llm-source/` (`lib/ruby_llm/**`).
- Each ported source file carries a header: `# ported from lib/ruby_llm/<x>.rb @ ruby_llm <version>`.

## Re-port to ruby_llm 2.2.3 (in progress)

ruby_llm 2.x rewrote the architecture (`providers/` + `protocols/` + `transport/`),
so the port is being redone file by file against the **v2.2.3** tag. Until it is
complete the tree is in transition:

- `src/crystal_llm.cr` requires **only** files already at 2.2.3. Sources still at
  1.16.0 stay on disk, unrequired, until they are ported (their header still says
  `@ ruby_llm 1.16.0`).
- `spec/` holds only specs whose subject is at 2.2.3. Everything else waits in
  `spec_legacy/`; a spec moves back when its subject is ported. `spec_legacy/`
  is now empty and removed.
- A type that ported code names before its own stage is declared in the least
  form ported code needs, and the real file replaces that declaration in the
  same change. (`forward_declarations.cr` did this for Context and Chat until
  their stage; it is gone.)
- `# TODO(2.0 port): needs <Type> — <what ruby_llm does>` marks every place that
  waits on an unported type. `grep -rn "TODO(2.0 port)" src` lists them.
- The shard version stays `1.16.0` until the public surface matches 2.2.3.

Ported so far (the data/value layer): `error`, `support/*`, `configuration`,
`tokens`, `cost`, `model` + `model/*`, `models` + `models/*`, `accounting/usage`,
`files/*`, and `models.json` / `aliases.json`.

The value layer is ported too: `message`, `chunk`, `thinking`, `citation`,
`choice`, `probability`, `content_filter`, `web_source`, `progress`,
`queued_message`, `tool_call` + `tool_call/collection`, `server_tool_call`,
`search_results`, `attachment`, `uploaded_file`, `downloaded_file`, `stored_file`,
and `request_shape` + `request_shape/*`. ruby_llm 2.x deleted `Content` and
`Content::Raw` (message content is a String, files are `Message#attachments`), so
`content.cr` is gone.

Tools are ported as well: `tool`, `tools/search`, `question`,
`input_required_error`, `support/rescuable`, the `chat/tool_*` files, and
`schema` (see "Tools, questions, and schemas").

So are Chat and what stands on it: `chat` + `chat/*`, `context`, `prompt` +
`prompt/context`, `workflow`, and the module-level `chat`, `context`,
`count_tokens`, `render_prompt`, `workflow`, and `providers` (see "Chat").

OpenTelemetry tracing and the test helper are ported (see "OpenTelemetry" and
"Test helper").

Evaluations are ported (see "Evaluations").

The MCP client and Task are ported: `mcp` + `mcp/*`, `task`, their parts of
Tool and Chat, `Context#mcp`, and `CrystalLLM.mcp` (see "MCP and tasks").

### Conventions the 2.x port adds

- **Layout follows upstream exactly**, subdirectories and module nesting included
  (`support/utils.rb` -> `src/crystal_llm/support/utils.cr`,
  `CrystalLLM::Support::Utils`). Crystal-only helper files say so in their header
  (`support/fiber_local.cr`, `support/json_value.cr`).
- **Every `to_h` returns `Hash(String, JSON::Any)`** with String keys, and every
  constructor that reads registry or wire data takes the same shape, so
  `Model.new(model.to_h)` round-trips as in Ruby.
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
  macro (or `nilable_string_option name`); provider files reopen `Configuration`
  and use the same macros. Each assignment bumps `Configuration#revision`.
- **Duck-typed collaborators become small base types**: `Instrumenter`,
  `Models::Registry::Store`, `Accounting::Usage::Ledger`,
  `Accounting::Usage::Owner`, `Provider::CapabilityAugmenter`,
  `Message::Conversation`, `QueuedMessage::Queue`,
  `Attachment::ProviderFileStore`. Optional methods are detected with
  `responds_to?`.
- **Fiber storage** (`Fiber[key]` in Ruby) is `Support::FiberLocal(T)`. Crystal
  fibers do not inherit it: code that spawns fibers carries it across with
  `Support::FiberStorage.snapshot` / `.inherit`.
- **Renames**: `.ruby_llm` event names end in `.crystal_llm`,
  `ruby_llm_usage_entries` is `crystal_llm_usage_entries`, `RUBYLLM_*` environment
  variables are `CRYSTAL_LLM_*`, and the cache directory is `crystal_llm`.
- **Specs** reset global state before each example (`spec/spec_helper.cr`) and
  never touch the network or the user's cache directory.
  `script/spec` runs them in a private network namespace (`unshare -rn`, loopback
  only) where the system allows it, so a host application firewall that holds
  new connections until it decides (OpenSnitch) cannot stall their local
  servers.

### Transport (`transport/*`)

The transport layer is ported: `transport/connection`, `error_middleware`,
`usage_middleware`, `signing_middleware`, `json_response`, `log_formatter`,
`release_request`, `event_stream_parser`, and `websocket_connection`.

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
- **No HTTP client shard.** The 1.16.0 port used `crest`; it is no longer a
  dependency.
- **Spec safeguard**: with `CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK` set (the spec
  helper sets it) the adapter and the WebSocket connection refuse any host that
  is not local.

### Providers and protocols (`provider`, `protocol`, `protocol/*`)

The base is ported: `provider`, `protocol`, `protocol/streaming`,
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
2xx body. `parse_unsupported_parameter(response) : String?` turns a 400 into
`UnsupportedParameterError`. A failed request's error carries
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
`chat_completions/*`, `providers/openai` + `openai/*`) are ported.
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
`providers/openai/responses`) is ported, and shows the patterns a protocol
built on another one follows:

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
`providers/anthropic`) is ported. `spec/protocols/anthropic_helper.cr`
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

**OpenRouter and xAI** (`providers/{openrouter,xai}` + their directories,
`protocols/{openrouter,xai}/*`) are ported, each with a Chat Completions and a
Responses dialect; `spec/support/{openrouter,xai}_provider.cr` are their spec
helpers.

- A protocol registered with `batches:` is `<Provider>::<Name>WithBatches`
  (`Providers::XAI::ChatCompletionsWithBatches`): a spec that calls the batch
  helpers subclasses that one.
- xAI's streaming transcription (`protocols/xai/streaming_transcription`)
  speaks a WebSocket that greets with `transcript.created` before it takes
  audio; its spec runs its own local server for that.

**Mistral and Azure** (`providers/{mistral,azure}` + their directories,
`protocols/{mistral,azure}/*`) are ported; `spec/support/{mistral,azure}_provider.cr`
are their spec helpers.

- Mistral's Conversations content parses into a `Protocols::Mistral::Content::Parsed`
  (ruby_llm: a Hash of `text`, `thinking`, `attachments`, `citations`).
- `Providers::Azure#azure_base_parts` is a `BaseParts` record whose mode is a
  String ("chat_endpoint", "deployment_base", "openai_v1_base",
  "resource_base"). `azure_deployments` is a `Hash(String, String)?`.
- Azure AI Speech fast transcription takes one `language:` and one `prompt:`,
  as every protocol does; candidate locales and more phrases go in
  `provider_options: {locales: [...], phraseList: {phrases: [...]}}`.
- Azure's Cohere protocol keeps the batch operations of `Protocols::Cohere`
  (Crystal cannot undefine them): they raise as on a protocol without
  batches, and `batches?` is false.

**The Gemini family** (`protocols/gemini` + `gemini/*`, `protocols/interactions`
+ `interactions/*`, `providers/gemini`) is ported; `spec/support/gemini_provider.cr`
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

**Vertex AI** (`providers/vertexai` + `vertexai/*`, `protocols/vertexai/*`) is
ported; `spec/support/vertexai_provider.cr` (`VertexSpec`) is its spec helper.

- Each publisher speaks its own protocol, nested in the provider as upstream:
  `VertexAI::Gemini < Protocols::Gemini`, `VertexAI::Anthropic <
  Protocols::Anthropic`, `VertexAI::Mistral` and `VertexAI::ChatCompletions <
  Protocols::ChatCompletions`, and the Google services under
  `Protocols::VertexAI` (batch prediction, embedding batches, Cloud Storage
  files, Vertex AI Search ranking, Cloud Text-to-Speech, hosted research). A
  protocol reaches the provider's `model_path`, `location_path`, and
  connections through `@provider.as(Providers::VertexAI)`.
- Google credentials: `providers/vertexai/google_auth.cr` (Crystal-only)
  supplies what the googleauth gem does: service account keys (a JWT signed
  with the `jwt` shard), gcloud user credentials, and the metadata server, found
  in googleauth's Application Default Credentials order. Other credential
  kinds (workload identity federation, impersonation) raise
  ConfigurationError. Every attempt is signed when it is sent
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
`converse/*`, `protocols/invoke_model` + `invoke_model/*`, `protocols/bedrock/*`)
is ported; `spec/support/bedrock_provider.cr` (`BedrockSpec`) is its spec helper.

- SigV4 is upstream's own implementation (`Bedrock::Auth`, on `openssl/hmac`);
  the `awscr-signer` shard the 1.16.0 port used is no longer a dependency.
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

### Standalone operations and their results

Ported: `accounting/operation`, `embedding`, `embedding_request`, `moderation`,
`image`, `video`, `video_job`, `speech`, `speech_chunk`, `transcription` +
`transcription/{segment,wav_audio}`, `transcription_chunk`, `ocr`, `rerank`,
`tokenization`, `cached_content`, `research_job`, `judgment`, `score`, `batch`,
and, because they need them, `fallback` and `chat/tool_call_ids`. The
module-level entry points (`CrystalLLM.embed`, `.paint`, `.transcribe`, ...)
forward to the class-level ones (`Embedding.embed`, ...).

- **Constructors keep ruby_llm's keywords** (`Embedding.new(vectors:, model:,
  sparse_vectors:, input_tokens:, reported_cost:)`), so a protocol builds a
  result as upstream does. A `raw:` or other provider value is stored as
  `JSON::Any` and may be given as one, as a Hash, or as a NamedTuple; counts
  take any integer.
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
- Batch stages real chats (`Chat#render`, `#complete?`, `#add_completion`,
  `#add_usage_entry`); the ids of a batch answer's tool calls are derived from
  `[provider, batch id, index]`, the index an integer as in ruby_llm.
- **Specs** drive the entry points through `spec/support/fake_operations.cr`:
  `FakeOps.with_server(replies) { |requests| CrystalLLM.embed("Hi", model:
  "embed-1", provider: :fakeops) }` speaks every operation, and
  `FakeOps.record` returns an instrumenter that keeps each event.

### Tools, questions, and schemas (`tool`, `tools/search`, `question`, `chat/tool_*`, `schema`)

Ported: `tool`, `tools/search`, `question`, `input_required_error`,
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
  Array(Attachment | JSON::Any) | Tool::Halt`). Hashes, NamedTuples, numbers,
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
  key, which the 1.16.0 port emitted). `Tool::SchemaDefinition` strips
  `$schema` and `title` for tool parameters, as upstream.
- `Chat#with_schema` takes what upstream takes: a Hash or NamedTuple, a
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

**What Chat provides.** The pieces above name the smallest contracts they need
from the chat, which is ported after them:

- `Question::Conversation` (include it in Chat): `answer(question : Question,
  value : JSON::Any?, values : Hash(String, JSON::Any))`, `decline(question :
  Question, note : JSON::Any?)`, `approve(question : Question, *, remember :
  Bool)`. `Question#answer(value = nil, **values)` converts its arguments and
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

### Chat (`chat`, `chat/*`, `context`, `prompt`, `workflow`)

Ported: `chat`, `chat/agent_run`, `context_budget`, `message_queue`,
`ownership`, `rescuable`, `run`, `chat/file_references` (see "File
stores"), `context`,
`prompt` + `prompt/context`, `workflow`, `Configuration#context_budget`, and
the Crystal-only `chat/typed_schema`.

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
- **Instrumentation**: `Support::Instrumentation::Value` gained Chat,
  ToolResult, `Thinking::Config`, and `Array(Hash(String, JSON::Any))`.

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
`rescuer=` (a `Chat::Rescuable::Rescuer`), `rescuing_with(agent) { }`, and
`agent_callback_receivers`. The agent run marker is a FiberLocal; fibers a run
spawns carry it with `Support::FiberStorage`.

**Seams for persistence.** `run=` (a `Chat::Run` subclass: `record_usage`,
`record_progress`, `chat_id`, `cache_key`, `owner`, `cancellation_requested?`,
`interrupted_by?`), `message_queue=` (a `Chat::Queue` subclass; the in-memory
one is built on first use), `tool_call_state=` (a `Chat::ToolCallState`
subclass), `messages=` (Messages, attribute Hashes, NamedTuples, or records
with `to_llm`, mixed), `usage_entries=`, `add_message`, `prepare_message(&taken)`,
`add_completion(response, record_usage:)`, `add_usage_entry`,
`take_queued_messages(steering_only:)`, `run_around_join(queued) {
|attributes| }`, `raise_if_pending_tool_calls!`, `close_unfinished_tool_calls`,
`continue_turn`, and the callbacks. Messages point back with
`Message::Conversation`.

CodeExecution (`with_code_execution`, `code_execution`, escalation
approvals) is ported, see "Code execution". MCP and Task are ported (see
"MCP and tasks").

**Crystal-only: typed structured output.** `with_schema(T)` for a type that
includes `JSON::Serializable` derives the schema from its instance variables
(nilable ones optional, `@[JSON::Field(key:)]` honoured, nested types and
arrays described), and `ask_as(message, T)` asks and returns `T.from_json` of
the answer, raising SchemaResponseError for an answer without content.

**Context** forwards every entry point with `context: self`, each with the
signature of its module-level counterpart (`judge` included; see "Judge");
`mcp` waits on MCP.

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
"a" << "b"`) does not work: write one call per root, or `push "a", "b"`. Locals are local variables of the template when their
names are valid Crystal locals, and all are in `local_assigns` (a NamedTuple:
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

### File stores (`file_store`, `file_store/*`, `chat/file_references`)

Ported: `file_store`, `file_store/{memory,directory}`, `file_store/converters`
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

**What CodeExecution and Agent consume** (upstream's calls, all ported):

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

### Code execution (`code_execution`, `code_execution/*`)

Ported: `code_execution` + `code_execution/{input_names,language,node_installation,packages,ruby_installation,workspace}`,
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
- **`execute(language, code, sandbox, reason, files, tool_call)`** is typed;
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
- `Sandbox.resolve` no longer calls itself for a class name, and its
  catch-all takes an `MXC::Sandbox` subclass held in a union: the compiler
  dropped the MXC runner from the type of the recursive form, and did not
  match the virtual metaclass to the `Value` restriction.
- `CodeExecution.mount_name` refuses `skills/...` by comparing with
  `Skill::Loader::MOUNT`, as upstream.
- Spec seams: `CodeExecution.max_output`, `.max_files`, `.max_model_text`
  (class properties; the constants keep upstream's values),
  `Workspace.store_roots`, `CodeExecution#sandbox_class`.
  `spec/support/code_execution_helpers.cr` (`CodeExecutionSpec`) builds
  chats on the scripted provider with a given sandbox, records events, and
  reads reports. A `rescue_from` on CodeExecution or Tool would apply to the
  whole suite, so those two examples are not ported.

### OpenTelemetry (`open_telemetry`, `open_telemetry/*`)

Ported: `open_telemetry` (`CrystalLLM::OpenTelemetry`, an `Instrumenter`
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

### Test helper (`test_helper`)

`src/crystal_llm/test_helper.cr` is ruby_llm's "Tests Without a Provider": an
application requires it from its spec helper, after "spec", and scripts what
every chat replies.

```crystal
require "spec"
require "crystal_llm/test_helper"
include CrystalLLM::TestHelper # registers a Spec.after_each that clears the script

stub_replies "Hello there", cost: 0.01
stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."
stub_replies CrystalLLM::ServerError.new("down")
stub_replies "A long reply", interval: 0.1 # seconds, or a Time::Span
```

- It is not required by `crystal_llm.cr` (ruby_llm's loader ignores it too):
  requiring it changes `Provider`. Crystal has no `prepend`, so
  `provider.cr` has a seam, `Provider.interceptor` (a
  `Provider::Interceptor`, nil by default), and the file installs
  `TestHelper::StubbedProvider` there. While a script is active,
  `Provider#initialize` skips `ensure_configured!` and the keyword
  `Provider#complete` returns the stub's reply before resolving a protocol.
  Redefining the two methods with `previous_def` fails to compile for
  subclasses with defaulted instance variables (Bedrock) or outside
  `CrystalLLM` (spec providers), hence the seam. As with ruby_llm's
  prepended module, a subclass's own `initialize` or `complete` runs first
  and reaches the stub through `super`; one that never calls `super` is not
  stubbed. Read and write the hook as `Provider.interceptor`: each subclass
  has its own copy of a class variable.
- `include` runs a `macro included` hook that registers the
  `Spec.after_each` (ruby_llm's `included` RSpec `after`); the methods can
  also be called on the module (`CrystalLLM::TestHelper.stub_replies`).
  There is no Minitest `after_teardown`.
- The script is shared across fibers and threads (a Mutex), replies come in
  order and the last repeats, a String streams word by word to `on_chunk`,
  and each reply reports one input and one output token and `cost:`.
- `stub_replies` takes at least one reply (a typed splat).

### Judge (`judge`, `judge/{builder,data,question}`)

Ported, with `CrystalLLM.judge` and `Context#judge`. A Judge class reads as
in ruby_llm:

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

### Evaluations (`evaluation`, `evaluation/*`)

Ported: `evaluation`, `evaluation/{assertions,case,dataset,evaluator,evidence,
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
  payloads with String keys; `Instrumentation::Value` gained `Time`,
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

### Sandbox (`sandbox`, `sandbox/{landlock,mxc}`) and MXC

Ported, with `Configuration#sandbox` (`Sandbox::Value`: a `Runner` or
`MXC::Sandbox`, its class, or its class name) and `CrystalLLM.sandbox`.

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

### MCP and tasks (`mcp`, `mcp/*`, `mcp/oauth/*`, `task`)

Ported: `mcp` and all of `mcp/` (client, collection, content, error, http,
stdio, listener, outages, param_headers, prompt, resource, resource_template,
result, session_expired, apps, input_request, input_required_error,
insufficient_scope_error, task, tool, oauth + `oauth/{key,memory_store,proofs}`),
`task`, the Task support in Tool (`Tool#resume`, `Tool#task`, the "task"
branch of `resume_call`, Task and `MCP::Result` in `ToolResult`), the Chat
integration (`with_mcp`, `mcp`, MCP tools in `tools` and `deferred_tools`, MCP
prompts in `ask`, outage notes, `check_requested_tool_choice`, `pending_tasks`,
cancelling and resuming tasks, `Message#mcp_result`), `Context#mcp`, and
`CrystalLLM.mcp`. `mcp/transport.cr` is Crystal-only (the contract ruby_llm
duck-types).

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
  Request options gained `on_open` (Crystal-only), which hands over the
  socket so a listener can close its stream.
- **Fibers, not threads.** The Listener runs in a fiber; stopping marks the run
  stopped (its cancellation checkpoint raises) and closes the streams the
  transport keeps open for it (`Client#interrupt`), where ruby_llm raises
  CancelledError into the thread. Callbacks run to their end. There is no
  Rails executor and no fork to follow.
- **stdio** reads the child's stdout in a fiber of its own and routes each
  message (to a subscription, to the server-request answerer, or to the
  request that waits). Crystal's `Process` cannot start a child in a process
  group, so stopping signals the server alone, as ruby_llm does where the
  platform has no process groups; children it leaves behind are not stopped.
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

### Agent (`agent`, `agent/*`, `agent_tool`)

Ported: `agent`, `agent/{callbacks,context_budget,join_callbacks,model_options,ownership,tool_conversion}`,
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
  reading `chat` there raises.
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
  `assume_model_exists`) does not compile; `new(inputs:)` takes a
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
  `count_tokens`, and `compact` run through `chat.rescuing_with(agent)`. A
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
  `system_instructions_persisted?`) and whose class answers
  `create`/`create!(model:, provider:, protocol:, assume_model_exists:)`
  and `find(id)`. `create`, `create!`, `find`, and `sync_instructions`
  follow upstream (instructions persisted unless `persist: false`, not
  rewritten when already persisted, the declared model's options applied
  only to a record on that model). The rest of the configuration is applied
  to `record.to_llm`. `chat_model` is the deprecated alias.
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

### Skills (`skill`, `skill/loader`)

Ported: `skill`, `skill/loader`, `Chat#with_skills` / `#skills`, the skill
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

## Versioning policy

- **At parity: adopt matching version numbers.** Once the public surface matches a
  given ruby_llm release, CrystalLLM `X.Y.Z` ⇔ ruby_llm `X.Y.Z`.
- **Now: `1.16.0`.** The public surface matches ruby_llm 1.16.0 (see the Status
  block below), so `shard.yml` and `VERSION` were bumped from the pre-parity
  `0.1.0` to `1.16.0` to match.
- Re-porting a new upstream release = `git diff <old-tag>..<new-tag>` on the gem,
  mapped file-by-file. The 1:1 layout keeps this mechanical.

## Layout mapping (ruby_llm → CrystalLLM)

| ruby_llm | CrystalLLM |
|---|---|
| `lib/ruby_llm.rb` | `src/crystal_llm.cr` |
| `lib/ruby_llm/<x>.rb` | `src/crystal_llm/<x>.cr` |
| `lib/ruby_llm/providers/<p>/**` | `src/crystal_llm/providers/<p>/**` |
| `lib/ruby_llm/active_record/**` | (separate shard) `crystal-llm-marten` |
| `models.json` / `aliases.json` | vendored verbatim, re-synced per release |

## Key Crystal divergences

See `docs/specs/2026-06-04-crystal-llm-port-design.md` §11 for the full list. In short:
tool arguments read from the `execute` signature while compiling (1.16.0 used an
explicit `param` macro; see "Tools, questions, and schemas"); `ToolResult`
union return; `JSON::Any` on the wire (`alias JSONData = Hash(String, JSON::Any)`);
typed `with_schema(T)`/`ask_as` + `DynamicTool` escape hatches; explicit-context
Agent API; symbols-as-runtime-data → `String`/enum. The standard library's HTTP
client replaces Faraday (see "Transport" above; 1.16.0 used the `crest` shard); SSE
parsed in-tree. **Utils.safe_constantize not ported:** Ruby runtime constant lookup
has no Crystal equivalent; its only consumer is ActiveStorage duck-typing (N/A).

### Smaller differences (2.2.3 parity audit)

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
- **`ResearchJob::InterruptedError`** is not ported: Crystal has no
  `Interrupt` exception (a signal is delivered to a handler, not raised in
  the fiber that waits), so a blocking `research` cannot cancel its job when
  the process is interrupted (see `research_job.cr`).
- **Crystal-only helpers** that stand in for Ruby libraries:
  `support/spell_checker.cr` (`Support::SpellChecker`, Ruby's
  `DidYouMean::SpellChecker`, which suggests the tool a model meant; the
  standard library has only `Levenshtein.find`) and
  `protocols/cohere/avro.cr` (`Protocols::Cohere::Avro`, a reader of the Avro
  object container files Cohere stores batch results and datasets in, where
  ruby_llm uses the optional avro gem; null, deflate, and Snappy blocks).

## Data files

`models.json` / `aliases.json` are **data, not code** — copy verbatim from the gem
and re-sync per release rather than re-deriving.

## Multipart uploads (done) — transcription + image editing

The media pipeline's file-upload paths are **ported** (previously deferred because
`Connection#post` sent a JSON-String body only):

- **`Connection#post_multipart(url, form, headers)`** POSTs `multipart/form-data` via
  crest (`Crest.post(url, form, multipart: true)`), with the same retry + error-map
  wrapping as `#post`. The *form* is `Hash(String, Crest::ParamsValue)`: String scalar
  fields plus IO/`File` values, which crest emits as file parts (sniffing filename +
  MIME). The JSON `#post` path stays for non-file requests (embed / moderate / image
  *generation*).
- **`Provider#transcribe`** routes through `post_multipart`: the audio is added as a
  `file` part (a real `File` opened from `build_audio_file_part`'s path) alongside the
  rendered non-file fields. OpenAI's `render_transcription_payload` no longer emits a
  `file` JSON placeholder — the pipeline owns the part.
- **Image editing** (`paint` with `with:`/`mask:` → `images/edits`) routes through
  `post_multipart`: `render_image_edit_form` builds `image[N]` + `mask` file parts via
  `build_upload_part` (ruby_llm's `build_upload_part(s)`), rejecting non-image sources
  with `UnsupportedAttachmentError`. In-memory / URL sources are materialized to a
  temp file (extension-named so crest sniffs MIME); the pipeline closes/cleans up file
  parts after the request (`close_file_parts`).

Residual deferral: `transcribe`'s `speaker_references` encoding still needs
`Attachment#for_llm` (the attachment-provider data-URL surface) and raises a clear
"deferred" error.

## Status: FULL PARITY (2026-06-08)

Every item on the roadmap below is now implemented. The full ruby_llm 1.15.0 surface is ported: all 13 providers (chat sync+stream, tool-call loop, tool_prefs, **vision/attachments for every provider**, thinking round-trip, structured output incl. Gemini/Vertex schema rewriter); the media pipeline (embed/paint/moderate/transcribe incl. multipart + `speaker_references`); **provider auth** (Bedrock SigV4 via `awscr-signer`, **VertexAI OAuth2 service-account bearer** via `jwt`, **Azure AAD client-credentials token** — the last exceeds ruby_llm, which only consumes a pre-minted token); instrumentation; cost aggregation (+ String-model-id `normalize_model`); the full Schema DSL; the explicit-context Agent (+ class macros); `Context#chat/embed/paint/moderate/transcribe/connection_for`; `Models.refresh!` (models.dev fetch **+ provider-fetch + merge**). The `crystal-llm-marten` companion adds `acts_as_chat/message/tool_call/model/agent`, the Marten generator commands, `Content::Raw` round-trip, `has_many tool_results`, and **attachment persistence via the optional `marten_storages` shard**.

**Genuine "within the limits of each language" items (NOT gaps — documented divergences):**
- **Agent prompt templates: ported via ECR** (not deferred). ruby_llm's runtime ERB `*.txt.erb` prompt files become compile-time **ECR** templates declared with `prompt_template "name"[, "#{__DIR__}/x.ecr"]` and rendered by `ctx.prompt("name")` in the Context's scope — so a template's `<%= user %>` resolves to the typed `input` getter (type-safe locals, stricter than ruby_llm). **The path is optional**: omit it and it is inferred by convention as `"#{__DIR__}/prompts/<class_snake_path>/<name>.ecr"` rooted at the agent's own source dir (the analog of ruby_llm's project-root `app/prompts/<class>/<name>.txt.erb`). Divergences: the path resolves at COMPILE time (the template ships in the binary; a missing file fails the build, not a runtime `PromptNotFoundError`), and arbitrary `**locals` aren't threaded (declare an `input`). The `instance_exec` runtime-context *blocks* (`instructions`/`tools`/… evaluated against a synthesized receiver) are the genuine Crystal limit — replaced by the typed explicit-context block API (Crystal has no `instance_exec`/`define_method`).
- **Concurrent tool execution: fibers-only** (ruby_llm 1.16.0 / `6695a859` + `6d850443`). `ToolConcurrency` runs a chat's tool calls concurrently, with `Chat#concurrency` + a `concurrency:` kwarg on `with_tool`/`with_tools` and `Configuration#tool_concurrency`. Ruby offers two modes (`:threads`, `:fibers`) and wraps each threaded call in the Rails executor; **Crystal's runtime concurrency IS fibers**, so `MODES = ["fibers"]` is the only mode, `concurrency: true` maps to `"fibers"` (not Ruby's `:threads` default), `"threads"` raises `ArgumentError` naming the available modes, and the Rails-executor wrap is N/A. The whole Ruby `run_with_threads`/`run_with_fibers`/`capture_result`/`run_tool_call`/`rails_executor` helper set collapses into one fiber-spawning `run` over a `Channel`. Public contract preserved: results come back in input order, `on_result` fires per call in COMPLETION order (so `handle_concurrent_tool_calls` appends tool-result messages as each finishes, serialized on the calling fiber), a failing call doesn't stop the others, the first error re-raises only after all complete, and a `Tool::Halt` records `halt_result` without cancelling in-flight calls. Two extra notes: (1) `Chat#normalize_tool_concurrency` treats a **blank/whitespace string as nil (disabled)** — the config DSL strips blank strings to nil for every option, but `Configuration#tool_concurrency : Bool | String` is a non-nilable union that can't carry that treatment, so it normalizes here instead. Divergence: this makes the port's `normalize_tool_concurrency` blank-tolerant on EVERY path, including the direct `concurrency:` kwarg (`with_tool`/`with_tools`); upstream Ruby's `normalize_tool_concurrency` has no such guard, so on that direct-kwarg path a blank string reaches `concurrency.to_sym` and RAISES `ArgumentError` — blank-stripping in Ruby lives only in the config DSL, one call site earlier, not in `normalize_tool_concurrency` itself. (2) `with_tools`'s splat is UNTYPED (`*tools`, not `*tools : Tool?`): a type-restricted splat can't be called with zero positional args in Crystal, and `with_tools(concurrency: …)` (no tools) is a supported call; each element is still type-checked at the `with_tool(tool)` call.
- **Index-keyed tool-call streaming** (ruby_llm 1.16.0 / `ff19c933`). Anthropic streams parallel tool calls as interleaved `content_block_start`/`content_block_delta` events distinguished only by an integer content-block `index`; `StreamAccumulator` now keys in-flight calls by a provider "stream key" (`@tool_call_ids_by_index : Hash(String, String)`, mapping stream key → tool-call id) instead of a single global `@latest_tool_call_id`, split into `start_tool_call`/`append_tool_call_fragment`/`find_tool_call` (same names as upstream). Two divergences from Ruby, both forced by Crystal's typed `Hash(String, ToolCall)` (vs Ruby's untyped hash, which can key by `nil` or an `Integer`): (1) Anthropic's `extract_tool_calls` (in `providers/anthropic/streaming.cr`, not `tools.rb`'s `tools.cr` counterpart — see file-location note below) stringifies the block index (`data["index"].to_s`) so the returned hash stays single-keyed; (2) Ruby's `nil` stream key (id-keyed providers with no index concept) becomes `stream_key == ""` in Crystal — the same empty-string-marks-continuation sentinel `ToolCall#id` already used pre-1.16.0, so `find_tool_call("")` falls back to `@latest_tool_call_id` exactly like Ruby's `find_tool_call(nil)`. **File-location divergence**: upstream's fix lives in `providers/anthropic/tools.rb`; this port had already located `extract_tool_calls` in `streaming.cr` (a pre-1.16.0 organizational choice, since it's an SSE-event→Chunk concern), so the parity fix was applied there instead of in `tools.cr`.
- **models.dev metadata: `reasoning_options` + registry resync** (ruby_llm 1.16.0 / `3f27b864`, `48f851db`). `Model::Info#reasoning_options` normalizes `data["reasoning_options"]` (preferred) or `metadata["reasoning_options"]` into `Array(Hash(String, JSON::Any))` — ruby_llm's `transform_keys(&:to_sym)` has no Crystal analogue (no runtime symbols), so keys stay String throughout; `#reasoning_option(type)`/`#reasoning_option_values(type)` mirror upstream's finder + `Array(...&.fetch(:values, nil))` (the latter as `[] of String` on a missing option/key). `#initialize` `.dup`s `@metadata` before `store_reasoning_options_metadata` mutates it in place (delete + re-set), matching ruby_llm's `data[:metadata]&.dup` — needed because Crystal's `JSON::Any#as_h` returns the underlying Hash by reference, not a copy, so skipping the dup would corrupt a caller's still-held parsed JSON. `models.cr` gained the matching upstream pieces: `xai` joined `MODELS_DEV_PROVIDER_MAP`; `MODELS_DEV_INPUT_MODALITIES`/`MODELS_DEV_OUTPUT_MODALITIES` intersect (`&`, Ruby and Crystal agree on set-intersection-preserving-receiver-order semantics) each side of `normalize_models_dev_modalities` against the models.dev-owned vocab; `models_dev_capabilities` grants `"reasoning"` when EITHER `reasoning` OR `reasoning_options` is present; `add_provider_metadata`'s capability union now strips `MODELS_DEV_AUTHORITY_CAPABILITIES` (function_calling/structured_output/reasoning/vision) from the PROVIDER side unless models.dev also grants them — models.dev is the authority for those four, so a stale/wrong provider-side claim no longer survives the merge (this is the actual bug upstream fixes, #782/#766). Also (`48f851db`): models.dev `created_at` now goes through Task 1's `Utils.iso_date_prefix_to_utc_midnight_string` (handles `YYYY-MM-DD`/`YYYY-MM`/`YYYY`) instead of a bare `"#{date} 00:00:00 UTC"` concat, which left month/year-only dates unparseable by `Info#to_time`. DeepSeek's `Capabilities` gained `context_window_for`/`max_tokens_for` (fixed constants) + `critical_capabilities_for`/`pricing_for` (model-id-keyed, `deepseek-v4-pro` gets `PRO_PRICES`). xAI's `Providers::XAI` dropped the hard-coded `IMAGE_MODELS`/`VISION_MODELS`/`REASONING_MODELS` id lists (vision/reasoning/function_calling/structured_output for chat models now come from models.dev via the provider-map addition above); the live `list_models` parse now only self-classifies image/video-*generation* models via `image_model?`/`video_model?` regex predicates (`\Agrok-(?:2-)?imagine-image`/`-video`, plus the legacy `grok-2-image-1212` id), giving every other model a bare `["streaming"]` capability.
- **Anthropic adaptive thinking + content formatting fixes** (ruby_llm 1.16.0 / `3f27b864` anthropic part, `a6a02653`, `a66e7005`). `Providers::Anthropic#build_thinking_payload(thinking, model)` (in `providers/anthropic/chat.cr`) now consults `Model::Info#reasoning_option(type)` instead of unconditionally requiring a budget: a budget on a model whose registry entry has the `budget_tokens` reasoning option → `enabled_thinking_payload` (`{thinking:{type:"enabled",budget_tokens:}}`); no budget + an effort (not `"none"`) on a model with the `effort` option → `adaptive_thinking_payload` (`{thinking:{type:"adaptive"},output_config:{effort:}}`); `effort == "none"` disables thinking outright; a budget/effort requested on a model that doesn't advertise the matching option raises `ArgumentError` naming the model id; no budget and no usable effort raises `ArgumentError` ("Anthropic adaptive thinking requires an effort"). `add_thinking_fields`/`resolve_effort`/`resolve_budget` are ported under the same names as upstream. The adaptive-thinking `output_config` and the schema-driven `output_config` (`build_output_config`) now MERGE (`Utils.deep_merge`, factored into a shared `merge_output_config` helper) instead of the schema clobbering thinking's `effort` key. Separately, `format_tool_call_message` (this port's location for upstream `tools.rb`'s `format_tool_call` — see the file-location divergence noted above) was stringifying `Content` via `.to_s` before formatting, silently dropping attachments on assistant tool-call messages; it now routes through the already-ported `append_formatted_content` (which concats an `Array` of formatted blocks rather than nesting them), matching `format_basic_message`, which was already correct. `Content#empty?` (attachments empty + text nil/blank) landed and is used by this exact guard (`unless content.empty?`) instead of a raw `.to_s`/nil check. `Content#add_attachment`/`build_attachment` now accept an existing `Attachment` and reuse it as-is (only re-wrapping via `Attachment.new(source.source, filename:)` when a NEW filename is given) — `add_attachment`'s parameter widened from `Source` to `Source | Attachment`; the `Source` alias itself (and the broader `Attachable` used by `Chat#ask`/`Content.new`) is untouched, so this is reachable via a direct `add_attachment(existing_attachment)` call, not yet via the public multi-source constructor path. `ErrorMiddleware::CONTEXT_LENGTH_PATTERNS` gained `/prompt is too long/i` so Anthropic's `"prompt is too long: N tokens > max maximum"` 400 maps to `ContextLengthExceededError` instead of `BadRequestError`.
- `railtie.rb` auto-wiring → N/A; Marten uses explicit `include` macros.
- Live-cloud verification needs real credentials (the structure is unit-tested offline; the spec suites BLOCK external network via `CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK`). Run the TaskPilot POC with a real key to exercise it end-to-end.

The original prioritized roadmap (kept for history):

## Path to full parity — roadmap (2026-06-04 audit)

A systematic parity audit (172 features) put CrystalLLM at **~80–85% functional parity** with ruby_llm 1.15.0: the core paths (chat ask/complete sync+stream, the tool-call loop, primitive/object/array Schemas, raw structured output, the facade, OpenAI/Anthropic/Gemini chat, base Configuration) are ported and working. **All remaining work below is now DONE (see the Status block above).**

**Critical (blocks real use — "looks ported but doesn't work"):**
1. **Provider auth** — ✅ **Bedrock DONE.** SigV4 is now threaded into every request via a `Provider#sign_headers(method, url, body)` hook (default `{}`), merged by the sync/stream/list pipeline (`provider_completion.cr` + `streaming.cr`). Bedrock overrides it (`providers/bedrock/auth.cr`) to compute SigV4 with the `awscr-signer` shard: it builds an `HTTP::Request` mirroring the crest call, sets `Host`, signs (service "bedrock", `bedrock_region`/`bedrock_api_key`/`bedrock_secret_key`; `bedrock_session_token` → `amz_security_token:`, so it lands in SignedHeaders), and lifts `Authorization`/`X-Amz-Date`/`X-Amz-Content-Sha256`(+`X-Amz-Security-Token`) back out. `models_url` returns the FULL control-plane URL (`https://bedrock.<region>.amazonaws.com/foundation-models`) so the list GET routes + signs against the control plane. Unit-tested structurally (no live AWS). **VertexAI: ✅ DONE** — `providers/vertexai/auth.cr` mints an OAuth2 bearer from a service-account key (builds + signs an RS256 JWT assertion via the `jwt` shard, exchanges it at the jwt-bearer grant endpoint, caches until `exp`). **Azure: ✅ DONE** — `providers/azure.cr` consumes a pre-minted `azure_ai_auth_token` (ruby_llm's only path) AND adds an AAD client-credentials flow (mints + caches a bearer when tenant/client id/secret are set — a divergence that EXCEEDS ruby_llm 1.15.0).
2. **Thinking round-trip** — ✅ **DONE.** `Message#thinking` (a `Thinking` value: text + signature) + the `thinking:` constructor kwarg + `Message#to_h` (incl. `thinking`/`thinking_signature`) landed, with the same field on `Chunk`. Inbound thinking is now attached instead of dropped: Anthropic (thinking/redacted_thinking blocks + streamed thinking_delta/signature_delta), Gemini (thought parts + thoughtSignature, sync + stream), OpenAI base (thinking content blocks + `reasoning_content`/`reasoning` keys, sync + stream — covers Mistral inbound), and OpenRouter (`reasoning` String / `reasoning_details` array via overridden extract helpers). `StreamAccumulator#append_thinking_from_chunk` folds streamed thinking and sets it on the final Message. Outbound: Anthropic prepends thinking/redacted_thinking blocks to assistant messages when thinking is enabled; OpenAI base re-emits `reasoning`/`reasoning_content`/`reasoning_signature`; OpenRouter emits `reasoning_details`; Mistral emits thinking content blocks. Residual: full structural `content`/`tool_calls` serialization in `Message#to_h` stays a crystal-llm-marten persistence concern.

**High:**
3. **Streaming error handling** — ✅ **DONE.** Generic SSE error mapping (`raise_if_stream_error` → `parse_streaming_error` → `ErrorMiddleware`) and the non-200 stream-start `map_error` path both landed. Bedrock binary-eventstream decode now landed too: `Bedrock#stream_response` overrides the SSE mixin to read `application/vnd.amazon.eventstream` frames off `body_io` (`decode_event_stream`/`read_event_frame` — big-endian total/headers len, prelude CRC32, payload, message CRC32 via `Digest::CRC32`), peels the base64 `{"bytes": …}` envelope (`decode_event_payload`), raises mapped errors for exception/`type:error` events (`stream_error_status`), and feeds the rest to `build_chunk`. CRC/truncation failures raise `Bedrock::EventStreamError`. *(M)*
4. **tool_prefs forwarding** — ✅ **DONE.** `Chat#complete_once` now passes `@tool_prefs` through `Provider#complete` → `render_payload` (a new `tool_prefs : Hash(String, String?)? = nil` param on the base hook + every provider override + both `complete` overloads). Each provider emits its wire-specific control: OpenAI-family `tool_choice` (`"auto"/"none"/"required"`/`{type:function,function:{name}}`) + `parallel_tool_calls` (`calls == "many"`); Anthropic `tool_choice {type: auto|none|any|tool, name?, disable_parallel_tool_use?}` (`calls == "one"`); Gemini/Vertex `toolConfig.functionCallingConfig` (mode AUTO/NONE/ANY + allowedFunctionNames; no parallel control); Bedrock `toolConfig.toolChoice` (`{auto:{}}`/nil/`{any:{}}`/`{tool:{name}}`); Mistral inherits OpenAI then maps required→"any"/single-tool normalization. The `:calls` per-turn limit still drives the forced-choice reset in chat.cr. Tested per provider + an end-to-end Chat threading/reset test.
5. **Vision/attachments parity + Gemini/Vertex structured-output schema** — Bedrock/Vertex emit no image blocks. **Gemini/Vertex structured-output schema: DONE.** The recursive GeminiSchema rewriter (uppercase TYPE values STRING/NUMBER/INTEGER/BOOLEAN/ARRAY/OBJECT, propertyOrdering, nullable, anyOf `[T,null]` collapse, `$ref`/`$defs`/`definitions` resolution-or-strip with override-merge + cycle guard, strip strict/additionalProperties) plus the `responseJsonSchema`-vs-`responseSchema` version gate (Gemini >= 2.5 -> cleaned raw schema; older -> rewritten) live in `providers/gemini/schema.cr` (`Providers::GeminiSchema` + `GeminiVersion`), SHARED by both the native Gemini and VertexAI providers via `structured_output_config(schema, model)`. Tested: nested object+array+enum+nullable+anyOf rewrite, $ref/$defs (+cycle), both gate branches, for Gemini and Vertex. **Vision/attachment blocks: DONE**, with one deferred inbound gap noted below. `providers/bedrock/media.cr` (`Bedrock::Media`) emits Converse `image`/`document` blocks (format + base64 bytes, doc-name sanitize + per-payload de-dup via `@used_document_names`), wired through `bedrock/chat.cr#render_attachment_blocks`. `providers/vertexai/media.cr` now emits Gemini-style `inline_data` parts (text-file -> `{text}`, image/audio/pdf/video -> `{inline_data}`, document/unknown -> UnsupportedAttachmentError) instead of raising NotImplementedError. DeepSeek/xAI attachment **gating** is ported as overridable `format_content` hooks on the OpenAI base: DeepSeek gates ALL media off (text-only); xAI permits images only (documents/audio -> UnsupportedAttachmentError). Tested in `spec/providers/attachment_media_spec.cr`. *DONE covers OUTBOUND attachment formatting only* — VertexAI's INBOUND attachment parsing (`build_response_content`/`build_inline_attachment`/`build_file_attachment`, turning a response's `inlineData`/`fileData` parts back into a `Content` with attachments) is still deferred: a VertexAI response carrying inline media collapses to text only, see the `DEFERRED (inbound...)` note at `src/crystal_llm/providers/vertexai/media.cr:24`. Native Gemini already has this wired via `providers/gemini/inbound_media.cr`; lifting the same logic into VertexAI (they share the wire format) is a queued follow-up, not yet started. *(M)*

**Medium:** 6. Instrumentation — ✅ **DONE.** `src/crystal_llm/instrumentation.cr` ports ruby_llm's `Instrumentation` module as `CrystalLLM::Instrumentation.instrument(name, payload, config) { |event| ... }` (surfaced on the facade as `CrystalLLM.instrument`). The ActiveSupport::Notifications seam is reified as an overridable `CrystalLLM::Instrumenter` base (concrete, not abstract — Crystal can't `abstract def` a free `forall T` return; the default `instrument` just yields, so a bare instance is a transparent instrumenter) plus a bundled `ProcInstrumenter`. `Configuration#instrumenter : Instrumenter? = nil` is added by reopening Configuration in instrumentation.cr (late-require pattern); `nil` = no-op. Payloads are `Hash(String, Instrumentation::Value)` (an explicit union of the live objects ruby_llm stuffs in — Chat/Message/Tool/ToolCall/token counts/etc; symbol keys → String). `Chat#complete` now wraps `complete_once` in `instrument_completion` (emits `chat.crystal_llm` with model/messages/tools/options + response-side token counts), and `execute_tool` wraps the call in `instrument_tool_call` (`tool_call.crystal_llm` + result/result_content). Event-name suffix renamed `ruby_llm` → `crystal_llm`. ruby_llm's `build_payload(**attributes)` kwarg-merge has no Crystal analogue (no runtime kwargs) — callers build the payload up-front. Tested in `spec/instrumentation_spec.cr` (configured recorder sees chat + tool_call events with expected keys; nil instrumenter is a transparent no-op). 7. Cost aggregation (`Chat#cost`/`Message#cost`/`Image#cost`). 8. Marten persistence completion (`acts_as_model`, full message persistence incl. thinking/content_raw/attachments). 9. Schema validator + conditionals (`any_of`/`one_of`/`define`/`$ref`). 10. Agent class macros (headers/schema/thinking/context).

**Low:** 11. typed `ask_as(T)` + legacy callbacks. 12. Models `refresh!`/json persistence. 13. Marten generators. 14. Transcription `speaker_references` + `Attachment#for_llm`.

**Quick wins (existing infra, just wiring):** ~~tool_prefs → `render_payload`~~ (DONE); non-200 guard on the stream path → `map_error`; ~~thread the done Bedrock SigV4 into requests~~ (DONE); `Image#to_blob` URL branch via `Connection.basic_get`; `CrystalLLM.deprecator` facade accessor; `Chat#cost`/`Message#cost` over the existing `Cost.aggregate` + Models registry.

## Foundation review (2026-06-04) — tracked deferrals

A multi-lens review validated the foundation (error, configuration, mime_type).
These items are **deliberately deferred** to a later phase — recorded here so they
read as decisions, not omissions:

- **`Configuration#instrumenter`** — deferred to the instrumentation port (typing it
  `String?` now would be wrong). `model_registry_file` / `model_registry_source` were
  added (pure data); only `instrumenter` waits.
- **`register_provider_options`** → there is no runtime registry method; each provider
  file reopens `class Configuration` and adds `property <provider>_api_key : String? = nil`
  (etc.) at compile time. `Provider.register`'s option-registration call is dropped.
  **Update (ruby_llm 1.16.0 / `93a47e3b`):** ruby_llm's `option` DSL now strips blank
  strings to nil in every setter. Since Crystal has no shared setter hook, every
  `String?` option (system-level in `configuration.cr` and provider-added) uses the
  `private macro nilable_string_option(name)` defined once in `configuration.cr`
  instead of bare `property foo : String? = nil` — it expands to an identical getter
  plus a setter that maps a blank/whitespace-only string to nil. Private macros ARE
  visible across files that reopen the same class (verified: no file-scoping like
  private top-level defs), so every provider file calls it the same way. Non-nilable
  and non-String options (Bool, Int32, Float64, …) are untouched — they can't hold
  blank-as-nil.
- **`Configuration#[]?(key : String)`** — a macro-over-`instance_vars` string-key reader
  (the Crystal analog of ruby_llm's `@config.send(req)`). Add when the **Connection**
  layer / first provider lands; it powers `ensure_configured!` / `configured?`.
- **`Error#response` is a concrete `Crest::Response?`** for now (correct — don't
  over-abstract pre-Connection). When **Connection** lands, narrow it behind a 2-method
  seam (`status`, `body`) that `Crest::Response` satisfies, or have Connection wrap
  responses before they reach `Error`.
- **`CrystalLLM.logger`** — the memoized top-level logger (`config.logger || ::Log.for(...)`,
  honoring `log_level`/`log_file`) is wired in the **Connection/logging** phase.
- **Secret redaction** — ruby_llm hides `*_key`/`*_secret`/`*_token` from `inspect`.
  `JSON::Serializable` covers *serialization* only, NOT `inspect`/`to_s`. When the first
  api-key property lands, add a redacting `Configuration#inspect`. (Design spec §13 was
  corrected accordingly.)
- **`MimeType.for` replaces marcel** — fixed precedence (magic bytes > filename >
  declared_type > octet-stream), a ~5-format sniff set, and a `Bytes?` first arg (callers
  materialize IO/Path → bytes). The **attachment** port must reproduce ruby_llm's
  two-stage detection (name-first, then re-sniff raw bytes if `octet-stream`) and the
  `audio/x-wav → audio/wav` normalization (verify `.m4a`/`.flac` stdlib-vs-marcel drift).
