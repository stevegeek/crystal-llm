# CrystalLLM

**A Crystal port of [ruby_llm](https://github.com/crmne/ruby_llm) by Carmine Paolino.**

One API for chat, tools, agents, and every other model operation, across 28
providers. CrystalLLM follows ruby_llm's public API and version numbers, so the
[ruby_llm guides](https://rubyllm.com) apply after swapping `RubyLLM` for
`CrystalLLM` and adding the types Crystal asks for.

```crystal
chat = CrystalLLM.chat
chat.ask "What's the best way to learn Crystal?"
chat.ask "What's in this image?", with: "crystal_conf.jpg"
chat.with_model("claude-sonnet-5").ask "Now say it as a haiku"

CrystalLLM.paint("a sunset over mountains in watercolor").save("sunset.png")
```

> **Status:** this README describes the port of ruby_llm **2.3.0**.
> [`PORTING.md`](PORTING.md) records what is ported and every place the
> Crystal API differs.

---

## Start with one line. Add files, tools, and agents

```crystal
# Just ask
puts CrystalLLM.chat.ask("What's the best way to learn Crystal?").content
```

```crystal
# Ask about files with a model that supports their input types
chat = CrystalLLM.chat(model: "gemini-3.7-flash")
chat.ask "What's in this image?", with: "crystal_conf.jpg"
chat.ask "What's happening in this video?", with: "video.mp4"
chat.ask "Describe this meeting", with: "meeting.wav"
chat.ask "Summarize this document", with: "contract.pdf"
chat.ask "Explain this code", with: "app.cr"

# Multiple files at once
chat.ask "Analyze these files", with: ["diagram.png", "report.pdf", "notes.txt"]
```

```crystal
# Stream responses
chat.ask "Tell me a story about Crystal" do |chunk|
  print chunk.content
end
```

```crystal
# Generate images
image = CrystalLLM.paint "a sunset over mountains in watercolor style"
image.save "sunset.png"

# Generate videos
video = CrystalLLM.animate "a paper boat sailing down a rainy gutter"
video.save "paper_boat.mp4"

# Compose music and sound effects
CrystalLLM.compose("An upbeat surf rock instrumental").save("surf.mp3")
```

```crystal
# Search the web and read pages, without a chat
search = CrystalLLM.search("Crystal 1.21 release notes", provider: :perplexity, limit: 5)
page = CrystalLLM.fetch(search.results.first.url, provider: :deepseek)
puts page.markdown
```

```crystal
# Create embeddings
embedding = CrystalLLM.embed "Crystal is fast and expressive"
embedding.vector

# Rank search results
documents = ["Reset your password in Settings.", "Invoices arrive by email."]
ranked = CrystalLLM.rerank("How do I reset my password?", documents, model: "rerank-v3.5")
ranked.results.first.document # the document as given: text, or a JSON object
```

```crystal
# Transcribe audio to text
transcript = CrystalLLM.transcribe "meeting.wav"
puts transcript.text

# Turn text into speech
speech = CrystalLLM.speak "Hello, welcome to CrystalLLM!"
speech.save "welcome.mp3"

# Extract document text as markdown
document = CrystalLLM.ocr "contract.pdf"
puts document.markdown

# Check whether a moderation model flags content
CrystalLLM.moderate("Some user-generated content").flagged?
```

```crystal
# Ask a typed question about your data
class Urgency < CrystalLLM::Judge
  probability :urgent, "Does this need attention today?"
end

Urgency.judge("Please refund my duplicate charge today.").urgent.probability
```

```crystal
# Let AI use your code
class Weather < CrystalLLM::Tool
  description "Get current weather"

  def execute(latitude : Float64, longitude : Float64)
    url = "https://api.open-meteo.com/v1/forecast?latitude=#{latitude}&longitude=#{longitude}&current=temperature_2m,wind_speed_10m"
    JSON.parse(HTTP::Client.get(url).body)
  end
end

chat.with_tools(Weather).ask "What's the weather in Berlin?"
```

The tool's parameters come from the types of `execute`'s arguments, read when
the program compiles. Arguments the model sends are checked and converted to
those types before `execute` runs; `parameter :name, description: "..."`
describes one for the model.

```crystal
# Get structured output
class ProductSchema < CrystalLLM::Schema
  string :name
  number :price
  array :features do
    string
  end
end

response = chat.with_schema(ProductSchema).ask "Analyze this product", with: "product.txt"
response.parsed
```

```crystal
# Or describe the answer with a Crystal type and get one back
struct Product
  include JSON::Serializable

  getter name : String
  getter price : Float64
  getter features : Array(String)
end

product = chat.ask_as("Analyze this product", Product, with: "product.txt")
product.price
```

```crystal
# Define an agent with instructions + tools
class WeatherAssistant < CrystalLLM::Agent
  model "gpt-6-luna"
  instructions "Be concise and always use tools for weather."
  tools Weather
end

WeatherAssistant.new.ask "What's the weather in Berlin?"
```

---

## Features

### Conversations

- **Chat:** conversations with `CrystalLLM.chat`, `ask`, and `say`
- **Streaming:** a block on `ask` receives each chunk as it arrives
- **Attachments:** images, video, audio, PDFs, and other documents with `with:`
- **Structured output:** a `CrystalLLM::Schema` or a `JSON::Serializable` type with `with_schema`; read the answer with `parsed` or `ask_as`, also while it streams
- **Validated answers:** check an answer with your own rules and let the model retry, with `with_schema(schema, validate:, retries:)`
- **Extended thinking:** `with_thinking`, and the model's reasoning on `Message#thinking`
- **Citations:** source citations from documents, search, and grounding with `with_citations`
- **Prompt caching:** `with_caching` and `cache_until_here`
- **Compaction:** condense long conversations with `with_compaction`, on every provider
- **Token counting:** count a request before you send it with `count_tokens`
- **Fallbacks and cancellation:** retry on backup models with `with_fallbacks`, stop a run with `cancel`
- **Message queueing:** add messages while a chat runs with `queue`

### Tools and agents

- **Tools:** let the model call your Crystal methods
- **Questions and approval:** a tool can `ask` the person running the chat, and `requires_approval` parks a call until someone approves it
- **Background tools:** let the model keep working while a slow call runs, with `background`
- **Limits:** a deadline for each call with `timeout`, and a budget for each turn with `with_tool_options(cost:)`
- **Provider tools:** web search, code execution, and MCP connectors run by the provider, with `with_provider_tools`
- **MCP:** connect to MCP servers over Streamable HTTP or stdio, with per-user inputs, tool filtering, tasks, and OAuth, with `CrystalLLM::MCP`
- **File stores:** keep attachments and long tool results out of the conversation with `with_file_store`
- **Agents:** reusable assistants with `CrystalLLM::Agent`
- **The agentic loop:** drive it yourself with `ask_later`, `step`, and `complete?`
- **Prompt templates:** ECR templates in `app/prompts`, rendered with `CrystalLLM.render_prompt`
- **Workflows:** correlate multi-step runs in your telemetry with `CrystalLLM.workflow`
- **Judgments:** probabilities, choices, and scores with `CrystalLLM::Judge` and `CrystalLLM.judge`
- **Code execution:** let the model run code in a sandbox on your own machine with `with_code_execution`, and call your tools from it with `tools: true`
- **Skills:** folders of instructions and scripts in the Agent Skills format, with `with_skills`
- **Evaluations:** datasets, criteria, and assertions with `CrystalLLM::Evaluation`

### Individual operations

- **Image generation:** `CrystalLLM.paint`
- **Video generation:** `CrystalLLM.animate`
- **Audio:** transcribe with `CrystalLLM.transcribe`, generate speech with `CrystalLLM.speak`
- **Music and sound:** songs, instrumentals, and sound effects with `CrystalLLM.compose`
- **Web search and fetch:** ranked results and pages as Markdown with `CrystalLLM.search` and `CrystalLLM.fetch`
- **Voices and vector stores:** manage a provider's with `CrystalLLM::Voice` and `CrystalLLM::VectorStore`
- **OCR:** documents to markdown with `CrystalLLM.ocr`
- **Embeddings:** `CrystalLLM.embed`
- **Reranking:** order retrieval candidates by relevance with `CrystalLLM.rerank`
- **Moderation:** flags, categories, and scores with `CrystalLLM.moderate`
- **Files:** upload once and reuse across chats with `CrystalLLM.upload`
- **Batches:** provider-side batch processing, often at a discount, with `CrystalLLM.batch`

### Production

- **Cost tracking:** a per-attempt usage ledger behind `chat.tokens` and `chat.cost`
- **Observability:** instrumentation events and OpenTelemetry tracing
- **Concurrency:** parallel tool calls on fibers
- **Model registry:** capabilities, limits, and pricing for every model, bundled and refreshable
- **JavaScript front ends:** stream a chat to the AI SDK's `useChat` or an AG-UI client with `CrystalLLM::UIStream`
- **Sandboxes:** Bubblewrap and Landlock on Linux, with no external sandbox library
- **Testing:** script what every chat replies in your specs, with no provider

---

## A closer look

### Tuning a chat

```crystal
chat = CrystalLLM.chat(model: "claude-sonnet-5")
  .with_instructions("You are a terse code reviewer.")
  .with_temperature(0.2)
  .with_thinking(effort: :high)

response = chat.ask "Is this loop correct? (1..10).each { |i| puts i }"
response.content
response.thinking.try(&.text)
response.tokens.input
chat.cost.total

chat.count_tokens "And this one?"                                # before sending
chat.with_caching.ask "Review the next file", with: "app.cr"      # cache the prefix
chat.with_fallbacks("gpt-6-luna", "gemini-3.7-flash")             # backup models
chat.with_provider_tools(:web_search).ask "What changed in Crystal 1.20?"
chat.queue "Use the EU numbers, not the US ones"                  # joins the running turn

CrystalLLM.models.chat_models.by_provider(:anthropic).each { |model| puts model.id }
```

### Tools that ask, wait, and stop

```crystal
class BookFlight < CrystalLLM::Tool
  description "Books a flight"
  parameter :destination, description: "The city to fly to"

  def execute(destination : String)
    seat = ask("Window or aisle?", choices: %w[window aisle])
    return "No seat chosen." unless seat
    "Booked a #{seat} seat to #{destination}"
  end
end

class DeleteAccount < CrystalLLM::Tool
  description "Deletes a customer account"
  requires_approval

  def execute(account_id : String)
    halt "Account #{account_id} deleted" # ends the turn without another model call
  end
end

chat = CrystalLLM.chat.with_tools(BookFlight, DeleteAccount)
chat.ask "Book me a flight to Lisbon"
if question = chat.pending_questions.first?
  question.answer "window"
  chat.complete
end
```

A paused call waits with no fiber blocked: `pending_questions` lists what is
waiting, `answer`, `approve`, and `decline` settle it, and `complete` carries on.

### File stores and MCP

```crystal
# Attachments are shown once, then named; the model reads them with file tools
chat = CrystalLLM.chat.with_file_store
chat.ask "Which clauses changed?", with: ["contract-v1.pdf", "contract-v2.pdf"]
chat.ask "Quote the new termination clause"

# Or keep the files in a folder, read-only for the model
CrystalLLM.chat.with_file_store("tmp/work", tools: %w[read])
```

```crystal
class Docs < CrystalLLM::MCP
  url "https://mcp.example.com/mcp"
  bearer_token { ENV["DOCS_TOKEN"]? }
end

CrystalLLM.chat.with_mcp(Docs).ask "Find the page about refunds"

# A server you only need once
github = CrystalLLM.mcp(url: "https://api.githubcopilot.com/mcp/")
CrystalLLM.chat.with_mcp(github)
```

### Files, batches, and workflows

```crystal
file = CrystalLLM.upload("handbook.pdf", provider: :openai)
CrystalLLM.chat(model: "gpt-6-luna").ask "What is the leave policy?", with: file

chats = %w[Paris Rome Madrid].map { |city| CrystalLLM.chat.ask_later("One fact about #{city}") }
batch = CrystalLLM.batch(chats)
batch.refresh.complete?

CrystalLLM.workflow("triage") do
  CrystalLLM.chat.ask "Classify this ticket"
end
```

### Agents

Declarations are macros, and inputs are typed:

```crystal
class SupportAgent < CrystalLLM::Agent
  model "claude-sonnet-5"
  inputs customer : Customer
  instructions { "You answer #{customer.name}, a customer of Acme Outfitters. Be brief." }
  tools SearchDocs
end

SupportAgent.new(customer: current_customer).ask "Where is my order R-1042?"
```

### Code execution and skills

Code runs in a sandbox class, never in your process:

```crystal
class ApplicationSandbox < CrystalLLM::MXC::Sandbox
  timeout 120
end

CrystalLLM.configure do |config|
  config.sandbox = ApplicationSandbox
end

chat = CrystalLLM.chat.with_skills(:invoices).with_code_execution(virtualenv: "/opt/sandbox/venv")
chat.ask "Bill order 1042 to ACME", with: "order-1042.json"
```

The sandbox runs on Bubblewrap, or Landlock where Bubblewrap cannot run, and
works on Linux only. It has no network access, so packages cannot be installed
from registries at run time: bake them into the image and point at them
(`virtualenv:`, `gem_home:`, `node_modules:`). Skills are folders under
`app/skills` holding a `SKILL.md`.

### Evaluations

A dataset of cases sits beside the evaluation
(`app/evals/support_evaluation.yml`), and correctness is checked by default:

```crystal
class ReturnsAgent < CrystalLLM::Agent
  instructions "Accept returns of unopened items within 30 days."
end

class SupportEvaluation < CrystalLLM::Evaluation
  def perform(input : JSON::Any)
    ReturnsAgent.new.ask(input.as_s)
  end
end

report = SupportEvaluation.run
report.passed?
report.cost.total
```

### OpenTelemetry

CrystalLLM records ruby_llm's GenAI spans and attributes through a small tracer
interface instead of depending on a tracing shard. Subclass
`CrystalLLM::OpenTelemetry::TracerProvider` (with its `Tracer` and `Span`) to
adapt the tracing library you use, then:

```crystal
CrystalLLM::OpenTelemetry.tracer_provider = MyTracing::Provider.new
CrystalLLM::OpenTelemetry.enable(content: false)
```

Message content stays out of spans unless you pass `content: true`.

### Testing without a provider

```crystal
# spec/spec_helper.cr
require "spec"
require "crystal_llm"
require "crystal_llm/test_helper"
include CrystalLLM::TestHelper # clears the script after each example
```

```crystal
it "greets" do
  stub_replies "Hello there"
  CrystalLLM.chat.ask("Hi").content.should eq "Hello there"
end

it "checks the weather" do
  stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."
  # ...
end
```

Replies come in order and the last one repeats. A reply can be text, a tool
call, or an exception to raise; `cost:` and `interval:` set what each reports
and how fast it streams.

Every other operation has a stub named after it, and the requests can be
asserted, stubbed or not:

```crystal
before_each { prevent_stray_requests } # fail what nothing stubs

it "indexes the document" do
  stub_embed [0.1, 0.2, 0.3]
  assert_llm_requests(1, only: :embed) { Document.index("Crystal") }
  assert_llm_requested :embed, input: "Crystal", dimensions: 512
end
```

---

## Providers

28 providers, plus any OpenAI-compatible API through a provider's
`*_api_base`. The table follows ruby_llm's provider coverage audit:
✓ is built in, ◐ partial. Each operation works only on models that offer it.

| Provider | Chat | Streaming | Tools | Structured output | Images in | Thinking | Embeddings | Image gen | Video gen | Speech | Music | Transcription | Moderation | OCR | Rerank | Judgments | Web search | Web fetch | Files | Batches |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| OpenAI (`:openai`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | | ✓ | ✓ | | | ✓ | | | ✓ | ✓ |
| Anthropic (`:anthropic`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | | | | | | | ✓ | ✓ |
| Gemini (`:gemini`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | ✓ | ✓ |
| Vertex AI (`:vertexai`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | ✓ | | | | ✓ | ✓ |
| Amazon Bedrock (`:bedrock`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | ✓ | ✓ | | ✓ | | | | ✓ | ✓ |
| Azure OpenAI / Foundry (`:azure`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | | ✓ | ✓ | ✓ | | | ✓ | ✓ |
| xAI (`:xai`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | ✓ | ✓ | | ✓ | | | | | | | ✓ | ✓ |
| DeepSeek (`:deepseek`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | | | | | ✓ | ✓ | ✓ | |
| Antigravity (`:antigravity`) | ✓ | ✓ | | | | | | | | | | | | | | | | | | |
| Claude Code (`:claude_code`) | ✓ | ✓ | ✓ | | | | | | | | | | | | | | | | | |
| Codex (`:codex`) | ✓ | ✓ | ✓ | | | | | | | | | | | | | | | | | |
| ChatGPT (`:chatgpt`) | ✓ | ✓ | ✓ | | | | | | | | | | | | | | | | | |
| GitHub Copilot (`:copilot`) | ✓ | ✓ | ✓ | | | | | | | | | | | | | | | | | |
| Cohere (`:cohere`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | ✓ | | ✓ | ✓ | | | | ✓ | ✓ |
| Mistral (`:mistral`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | | ✓ | ✓ | ✓ | | | | | ✓ | ✓ |
| OpenRouter (`:openrouter`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | | | ✓ | ✓ | | | ✓ | ✓ |
| Perplexity (`:perplexity`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | | | ✓ | ✓ | | ✓ | ✓ |
| Deepgram (`:deepgram`) | ✓ | ✓ | ✓ | | | | | | | ✓ | | ✓ | | | | | | | | |
| ElevenLabs (`:elevenlabs`) | | | | | | | | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | ✓ | |
| Ollama (`:ollama`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | ✓ | | ✓ | | | | ✓ | | | | |
| Ollama Cloud (`:ollama_cloud`) | ✓ | ✓ | ✓ | | ✓ | ✓ | | | | | | | | | | ✓ | ✓ | ✓ | | |
| GPUStack (`:gpustack`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | | | ✓ | | | | | |
| Hetzner (`:hetzner`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | | | | | | | |
| Meta (`:meta`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | | | | ✓ | | | | | | | ✓ | |
| MiniMax (`:minimax`) | ✓ | ✓ | ✓ | | ✓ | ✓ | | ✓ | ✓ | ✓ | | ✓ | | | | | | | ✓ | |
| Moonshot AI (`:moonshot`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | | | | | | | ✓ | | | ✓ | ✓ | ✓ | ✓ |
| TypeSafe (`:typesafe`) | | | | | | | | | | | | | | | | ✓ | | | | |
| Z.ai (`:zai`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | | ✓ | ✓ | | | ✓ | | ✓ | | | ✓ | ✓ | ✓ | |

Restrictions per model and endpoint, partial paths, and the remaining gaps are
in ruby_llm's [Provider API Coverage](https://rubyllm.com/provider-coverage/)
page. Providers choose a wire protocol per request (for OpenAI, Responses by
default and Chat Completions where a model needs it); `<provider>_protocol`
overrides the choice.

---

## Installation

Add the shard to `shard.yml`:

```yaml
dependencies:
  crystal_llm:
    github: stevegeek/crystal-llm
```

Then run `shards install`. CrystalLLM needs Crystal 1.20 or later. It uses the
standard library's HTTP client and has one runtime dependency, the
[jwt](https://github.com/crystal-community/jwt) shard, for Google and MCP
OAuth credentials.

## Configuration

```crystal
require "crystal_llm"

CrystalLLM.configure do |config|
  config.openai_api_key = ENV["OPENAI_API_KEY"]?
  config.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]?
  config.gemini_api_key = ENV["GEMINI_API_KEY"]?
  config.ollama_api_base = "http://localhost:11434/v1"

  config.default_model = "claude-sonnet-5"
  config.request_timeout = 120
  config.max_retries = 3
end
```

Each provider adds its own options (`<provider>_api_key`, `<provider>_api_base`,
and others such as `bedrock_region` or `vertexai_project_id`). A blank String
counts as unset, so an unset environment variable leaves the option off.
`CrystalLLM.context` gives an isolated copy of the configuration, for a tenant
or a single request:

```crystal
tenant = CrystalLLM.context do |config|
  config.openai_api_key = "tenant-key"
end
tenant.chat.ask "Hello from a tenant"
```

## How the Crystal API differs

The names and shapes are ruby_llm's wherever Crystal allows. Where it does not:

| ruby_llm | CrystalLLM |
|---|---|
| Tool parameters read from `execute`'s keywords at run time | Read from `execute`'s typed arguments at compile time; arguments are converted to those types |
| Schemas through the schematist gem | `CrystalLLM::Schema`, an in-tree port of schematist with the same DSL |
| `with_schema` with a schema class or Hash | The same, plus a `JSON::Serializable` type and `ask_as(message, T)` |
| Symbols as data (roles, statuses, modes) | Strings; parameters documented with Symbols take `String \| Symbol` |
| Option Hashes with Symbol keys | `Hash(String, JSON::Any)`; setters also take NamedTuples and keywords |
| `instance_exec` blocks in Judge, MCP, and Agent declarations | Macros; blocks run with the declaring object as receiver; `inputs name : Type` |
| ERB prompts read at run time | ECR templates (`*.txt.ecr`) compiled in; `render_prompt` is a macro |
| Faraday and its middleware | The standard library's `HTTP::Client` under an in-tree middleware stack |
| Threads or fibers for tool concurrency | Fibers only |
| The opentelemetry-api gem | A tracer interface you adapt to your tracing library |
| The mxc gem | An in-tree port of the parts ruby_llm uses (Linux: Bubblewrap, Landlock) |
| `.ruby_llm` events, `RUBYLLM_*` variables | `.crystal_llm` events, `CRYSTAL_LLM_*` variables |
| Rails integration | Not part of this shard |

[`PORTING.md`](PORTING.md) lists every divergence and what is not ported.

## Documentation

ruby_llm's documentation describes the same API:
[Guides](https://rubyllm.com/getting-started/) ·
[Models](https://rubyllm.com/available-models/) ·
[Providers](https://rubyllm.com/configuration-providers/) ·
[What's new in 2.3](https://rubyllm.com/whats-new-in-2-3/).
Read it with the table above in mind, and [`PORTING.md`](PORTING.md) for the
details of each part.

## Development

```bash
script/shards install   # fetch dependencies
script/spec             # run the spec suite
script/cr tool format   # format
```

The `script/*` wrappers run `crystal` and `shards` through
[mise](https://mise.jdx.dev), with the version pinned in `mise.toml`. The specs
never reach the network: they talk only to servers they start on 127.0.0.1, and
where the system allows unprivileged user namespaces `script/spec` runs them in
a private network namespace with only a loopback interface. Set
`CRYSTAL_LLM_SPEC_NETNS=0` to use the host's network.

[`RIGOR.md`](RIGOR.md) describes how this port was made and checked.

## Credits

CrystalLLM is a derivative work of **ruby_llm** by
[Carmine Paolino](https://github.com/crmne). The API design, provider
implementations, model registry data, and architecture are his and the ruby_llm
contributors'. This shard ports them to Crystal.

- Original project: https://github.com/crmne/ruby_llm
- Original documentation: https://rubyllm.com
- Ported from: ruby_llm 2.3.0

## License

MIT. See [`LICENSE`](LICENSE).

ruby_llm is MIT-licensed, © 2025 Carmine Paolino. All original work is
© Carmine Paolino and the ruby_llm contributors. The Crystal port is © 2026 the
CrystalLLM authors.
