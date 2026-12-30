# ported from lib/ruby_llm/mcp.rb @ ruby_llm 2.3.0
require "json"
require "uuid"
require "./support/inspectable"
require "./support/rescuable"
require "./task"
require "./mcp/error"
require "./mcp/session_expired"
require "./mcp/insufficient_scope_error"
require "./mcp/input_request"
require "./mcp/input_required_error"
require "./mcp/apps"
require "./mcp/content"
require "./mcp/result"
require "./mcp/prompt"
require "./mcp/resource"
require "./mcp/resource_template"
require "./mcp/param_headers"
require "./mcp/event"
require "./mcp/event_page"
require "./mcp/event_subscription"
require "./mcp/event_type"
require "./mcp/event_delivery"
require "./mcp/transport"
require "./mcp/client"
require "./mcp/http"
require "./mcp/stdio"
require "./mcp/listener"
require "./mcp/oauth"
require "./mcp/task"
require "./mcp/tool"
require "./mcp/skill"
require "./mcp/outages"
require "./mcp/collection"

module CrystalLLM
  # An MCP is a client for a Model Context Protocol server. Describe the
  # server to connect to in a subclass, the way you describe a Tool, then hand
  # an instance to a chat:
  #
  #     class Linear < CrystalLLM::MCP
  #       url "https://mcp.linear.app/mcp"
  #       inputs user : User
  #       bearer_token { user.try(&.linear_token) }
  #     end
  #
  #     linear = Linear.new(user: current_user)
  #     linear.tools                     # => [#<CrystalLLM::MCP::Tool name: "list_issues", ...>, ...]
  #     linear.list_issues(query: "bug") # => #<CrystalLLM::MCP::Result ...>
  #
  # A `url` connects over Streamable HTTP; a `command` starts a local server
  # that speaks over stdio:
  #
  #     class Files < CrystalLLM::MCP
  #       command "npx", "-y", "@modelcontextprotocol/server-filesystem", "."
  #     end
  #
  # A `transport` carries the messages any other way, such as through a
  # tunnel to a server behind a firewall.
  #
  # Settings that depend on runtime state take a block, a Proc literal, or a
  # method name, evaluated on the instance, so declared `inputs` and private
  # methods are available. `CrystalLLM.mcp` builds one inline when a class is
  # not worth writing.
  #
  # Divergences from ruby_llm, where Crystal differs from Ruby:
  #
  # - **The class-level settings are macros and class methods** that write to
  #   `MCP.settings`; called without an argument, most return the value as
  #   ruby_llm's do, and every value is readable on `settings` (`Linear.settings.url`).
  #   A block, a Proc literal (`-> { user.token }`), or a method name given
  #   as a Symbol becomes a method of the class, so it runs on the instance
  #   as `instance_exec` and `send` make it in Ruby.
  # - **Inputs are declared with their types** (`inputs user : User`), and
  #   read as nilable getters. An input declared by name alone reads as the
  #   union of every input type.
  # - **Symbols as data are Strings**: changes announced to `after_change`
  #   ("tools", "prompts", "resources"), input request kinds ("form",
  #   "url"), log levels, task statuses, and tool visibility.
  # - **A `wrap:` method receives the arguments as a Hash** (`def
  #   extract_text(result : CrystalLLM::MCP::Result, arguments : Hash(String,
  #   JSON::Any))`) where ruby_llm passes keywords.
  # - **Every server tool is also a method**, through `method_missing`, as in
  #   ruby_llm. A call that is not a server tool raises ArgumentError.
  # - **`CrystalLLM.mcp` and `MCP.define` return settings, not a class**: an
  #   `MCP::Definition`, whose `new` builds an `MCP::Inline`.
  # - The OAuth owner is the String the credential store keys it by: its
  #   `to_gid` when it has one, or `to_s`.
  class MCP
    include Support::Inspectable
    include Support::Rescuable

    # :nodoc:
    INPUT_ROUNDS = 10
    # :nodoc:
    INPUT_REQUESTS = %w[form url]
    # :nodoc:
    INLINE_SETTINGS = %w[url command transport bearer_token directory timeout prefix input_requests log_level]
    # :nodoc:
    LOG_LEVELS = %w[debug info notice warning error critical alert emergency]
    # :nodoc:
    POLL_INTERVAL = 1.0
    # :nodoc:
    UNKNOWN_TOOL_ERRORS = [-32_601_i64, -32_602_i64]

    # What `after_change` callbacks receive: "tools", "prompts", or
    # "resources" when the server's list of them changes, the Resource whose
    # content changed, or the Task whose status changed.
    alias Change = String | Resource | Task

    # What a `wrap:` method returns the model's view of a result with.
    alias Wrap = Proc(MCP, Result, Hash(String, JSON::Any), ToolResult)

    # A value that is given, or read on the MCP instance when it is needed.
    #
    # :nodoc:
    struct Setting(T)
      def initialize(@value : T | Proc(MCP, T))
      end

      def self.new(value : Proc(T)) : self
        new(->(_mcp : MCP) { value.call })
      end

      def resolve(mcp : MCP) : T
        value = @value
        value.is_a?(Proc(MCP, T)) ? value.call(mcp) : value
      end

      # The value when it was given, not read on the instance.
      def literal : T?
        value = @value
        value unless value.is_a?(Proc(MCP, T))
      end

      def literal? : Bool
        !@value.is_a?(Proc(MCP, T))
      end
    end

    # How a declaration shapes a server tool (`MCP.tool`).
    #
    # :nodoc:
    class ToolOptions
      property rename : String? = nil
      property description : String? = nil
      property fixed_arguments : Hash(String, Setting(JSON::Any))? = nil
      property wrap : Wrap? = nil

      def merge(other : ToolOptions) : ToolOptions
        merged = ToolOptions.new
        merged.rename = other.rename || rename
        merged.description = other.description || description
        merged.fixed_arguments = other.fixed_arguments || fixed_arguments
        merged.wrap = other.wrap || wrap
        merged
      end
    end

    # The options of `MCP.oauth`.
    #
    # :nodoc:
    class OAuthSettings
      getter owner : Setting(String?)?
      getter scopes : Array(String)?
      getter client_id : Setting(String?)?
      getter client_secret : Setting(String?)?
      getter grant : String?
      getter private_key : Setting(String?)?
      getter assertion : Setting(String?)?
      getter identity_provider : Hash(String, Setting(String?))?
      getter authorization_params : Hash(String, Setting(String))?

      def initialize(*, @owner : Setting(String?)? = nil, scopes : Array(String) | String | Nil = nil,
                     @client_id : Setting(String?)? = nil, @client_secret : Setting(String?)? = nil,
                     grant : String | Symbol | Nil = nil, @private_key : Setting(String?)? = nil,
                     @assertion : Setting(String?)? = nil, @identity_provider : Hash(String, Setting(String?))? = nil,
                     @authorization_params : Hash(String, Setting(String))? = nil)
        @scopes = scopes.is_a?(String) ? [scopes] : scopes
        @grant = grant.try(&.to_s)
        if (name = @grant) && !OAuth::GRANTS.includes?(name)
          raise ArgumentError.new("Unknown OAuth grant: #{name}")
        end
        @authorization_params.try { |params| OAuth.check_authorization_params(params.transform_values { "" }) }
      end
    end

    # What an MCP class declares about its server. A subclass starts from a
    # copy of its parent's; `MCP.define` builds one for `CrystalLLM.mcp`.
    class Settings
      # The name of the class the settings belong to, or nil for settings
      # `MCP.define` built.
      getter class_name : String?

      property url : Setting(String)? = nil
      property? allow_http : Bool = false
      property command : Array(Setting(String))? = nil
      property transport : Setting(Transport)? = nil
      property directory : Setting(String)? = nil
      property env = {} of String => Setting(String)
      property headers = {} of String => Setting(String)
      property bearer_token : Setting(String?)? = nil
      property oauth : OAuthSettings? = nil
      property timeout : Float64? = nil
      property input_names = [] of String
      property only : Array(String)? = nil
      property except = [] of String
      property prefix : String? = nil
      property named_tools = [] of {String, ToolOptions}
      property added_tools = [] of Proc(MCP, CrystalLLM::Tool)
      property approvals = [] of {Array(String), Proc(MCP, MCP::Tool, Bool)?}
      property deferrals = [] of Array(String)
      property after_progress = [] of Proc(MCP, Progress, Nil)
      property after_change = [] of Proc(MCP, Change, Nil)
      property before_input_request = [] of Proc(MCP, Question, Nil)
      property input_requests : Array(String)? = nil
      property extensions = {} of String => Hash(String, JSON::Any)
      property log_level : String? = nil
      property default_name : String? = nil

      def initialize(@class_name : String? = nil)
      end

      # :nodoc:
      def inherit(class_name : String?) : Settings
        copy = dup
        copy.class_name = class_name
        copy.command = @command.try(&.dup)
        copy.env = @env.dup
        copy.headers = @headers.dup
        copy.input_names = @input_names.dup
        copy.only = @only.try(&.dup)
        copy.except = @except.dup
        copy.named_tools = @named_tools.dup
        copy.added_tools = @added_tools.dup
        copy.approvals = @approvals.dup
        copy.deferrals = @deferrals.dup
        copy.after_progress = @after_progress.dup
        copy.after_change = @after_change.dup
        copy.before_input_request = @before_input_request.dup
        copy.input_requests = @input_requests.try(&.dup)
        copy.extensions = @extensions.dup
        copy.default_name = nil
        copy
      end

      protected setter class_name : String?

      # The kinds of questions the server may ask, "form" and "url" unless
      # `MCP.input_requests` says otherwise.
      def accepted_input_requests : Array(String)
        @input_requests || INPUT_REQUESTS
      end

      # :nodoc:
      def literal_url : String?
        @url.try(&.literal)
      end

      # :nodoc:
      def literal_command : Array(String?)
        (@command || [] of Setting(String)).map(&.literal)
      end

      # Whether the endpoint is given, not read on an instance, so every MCP
      # of these settings reaches the same server.
      #
      # :nodoc:
      def endpoint_literal? : Bool
        return false if @transport

        parts = [@url].compact + (@command || [] of Setting(String))
        parts.all?(&.literal?)
      end

      # :nodoc:
      def endpoint : String
        literal_url || literal_command.compact.join(' ')
      end

      # The name an MCP of these settings has in a chat, derived from the
      # class name, or for `CrystalLLM.mcp`, from the url or the command.
      #
      # :nodoc:
      def name : String?
        @default_name.try { |name| return name }
        @class_name.try { |name| return Support::Utils.underscore(name.split("::").last) }

        url_value = literal_url
        command_value = literal_command
        default_name_for(url_value, command_value) if url_value || command_value.any?
      end

      # :nodoc:
      def derived_name? : Bool
        @class_name.nil? && @default_name.nil?
      end

      # Builds an MCP with these settings, as an `MCP::Inline`.
      def new(*, context : Context? = nil) : MCP
        Inline.new(context: context).tap(&.inline_settings = self)
      end

      private def default_name_for(url : String?, command : Array(String?)) : String
        return File.basename(command.first?.to_s) unless url

        labels = HTTP.parse(url).host.to_s.split('.')
        unless labels.size == 1 || labels.all?(&.matches?(/\A\d+\z/))
          labels = labels[0...-1] - %w[mcp api www]
        end
        labels.join('_')
      end
    end

    # The settings `MCP.define` builds: `new` builds the MCP.
    alias Definition = Settings

    # A declared input's value. `inputs` reads it back as its type.
    #
    # :nodoc:
    abstract class Input
      abstract def value
    end

    # :nodoc:
    class InputValue(T) < Input
      getter value : T

      def initialize(@value : T)
      end
    end

    @@settings : Settings? = nil

    # The settings of this class: what the class-level declarations wrote.
    def self.settings : Settings
      @@settings ||= Settings.new("MCP")
    end

    macro inherited
      @@settings : ::CrystalLLM::MCP::Settings? = nil

      # :nodoc:
      def self.settings : ::CrystalLLM::MCP::Settings
        @@settings ||= {{ @type.superclass }}.settings.inherit({{ @type.name.stringify }})
      end

      # Copies the parent's settings now, as ruby_llm's `inherited` does.
      settings
    end

    # Defines the method a Symbol, a Proc literal, or a block given as a
    # setting stands for, so it runs on the instance.
    #
    # :nodoc:
    macro __setting_method(tag, value, type, id = nil)
      {% if value.is_a?(SymbolLiteral) %}
        # :nodoc:
        def __mcp_{{ tag.id }}_{{ value.id.gsub(/[?!=]/, "_") }} : {{ type }}
          {{ value.id }}
        end
      {% elsif value.is_a?(ProcLiteral) %}
        # :nodoc:
        def __mcp_{{ tag.id }}_{{ (id || "#{value.line_number}_#{value.column_number}").id }} : {{ type }}
          {{ value.body }}
        end
      {% end %}
    end

    # The Setting for *value*: read on the instance through the method
    # `__setting_method` defined, or given.
    #
    # :nodoc:
    macro __setting(tag, value, type, id = nil)
      {% if value.is_a?(SymbolLiteral) %}
        ::CrystalLLM::MCP::Setting({{ type }}).new(->(%mcp : ::CrystalLLM::MCP) {
          %mcp.as({{ @type }}).__mcp_{{ tag.id }}_{{ value.id.gsub(/[?!=]/, "_") }}.as({{ type }})
        })
      {% elsif value.is_a?(ProcLiteral) %}
        ::CrystalLLM::MCP::Setting({{ type }}).new(->(%mcp : ::CrystalLLM::MCP) {
          %mcp.as({{ @type }}).__mcp_{{ tag.id }}_{{ (id || "#{value.line_number}_#{value.column_number}").id }}.as({{ type }})
        })
      {% elsif value.is_a?(NilLiteral) %}
        nil
      {% else %}
        ::CrystalLLM::MCP::Setting({{ type }}).new({{ value }})
      {% end %}
    end

    # Defines the method a callback given as a Symbol, a Proc literal, or a
    # block stands for, and adds the callback to *list*.
    #
    # :nodoc:
    macro __callback(list, value, type, id = nil)
      {% if value.is_a?(SymbolLiteral) %}
        {% name = "__mcp_#{list.id}_#{value.id.gsub(/[?!=]/, "_")}".id %}
        # :nodoc:
        def {{ name }}(argument : {{ type }}) : Nil
          {{ value.id }}(argument)
          nil
        end
      {% elsif value.is_a?(ProcLiteral) %}
        {% name = "__mcp_#{list.id}_#{(id || "#{value.line_number}_#{value.column_number}").id}".id %}
        {% argument = value.args.empty? ? "_argument".id : value.args[0].name.id %}
        # :nodoc:
        def {{ name }}({{ argument }} : {{ type }}) : Nil
          {{ value.body }}
          nil
        end
      {% else %}
        {% raise "#{list.id} takes a method name or a block" %}
      {% end %}
      settings.{{ list.id }} << ->(%mcp : ::CrystalLLM::MCP, %argument : {{ type }}) {
        %mcp.as({{ @type }}).{{ name }}(%argument)
      }
    end

    # Sets the server's Streamable HTTP endpoint: a URL, or a block or method
    # name that returns one.
    #
    #     url "https://mcp.linear.app/mcp"
    #
    # Plain HTTP is only allowed for loopback addresses. Pass
    # `allow_http: true` for a server on a network you trust, such as a
    # Compose or Kubernetes service. Anyone on that network can read and
    # change the traffic, including any token you send.
    #
    #     url "http://tools:4011/mcp", allow_http: true
    macro url(value = nil, allow_http = false, &block)
      {% if block %}
        {% id = "#{block.line_number}_#{block.column_number}" %}
        __setting_method(url, -> { {{ block.body }} }, ::String, {{ id }})
        settings.allow_http = {{ allow_http }}
        settings.url = __setting(url, -> { {{ block.body }} }, ::String, {{ id }})
      {% elsif value.is_a?(NilLiteral) %}
        settings.url.try(&.literal)
      {% else %}
        __setting_method(url, {{ value }}, ::String)
        settings.allow_http = {{ allow_http }}
        settings.url = __setting(url, {{ value }}, ::String)
      {% end %}
    end

    # Sets the command that starts a local server speaking over stdio. The
    # process starts on the first request. Parts may be method names or Proc
    # literals, read each time the process starts.
    #
    #     command "npx", "-y", "@modelcontextprotocol/server-filesystem", "."
    macro command(*argv)
      {% if argv.empty? %}
        settings.literal_command
      {% else %}
        {% parts = [] of ASTNode %}
        {% for part in argv %}
          {% if part.is_a?(ArrayLiteral) %}
            {% parts = parts + part %}
          {% else %}
            {% parts << part %}
          {% end %}
        {% end %}
        %parts = [] of ::CrystalLLM::MCP::Setting(::String)
        {% for part, index in parts %}
          {% if part.is_a?(SymbolLiteral) || part.is_a?(ProcLiteral) %}
            __setting_method(command, {{ part }}, ::String)
            %parts << __setting(command, {{ part }}, ::String)
          {% else %}
            ::CrystalLLM::MCP.command_parts({{ part }}).each { |%part| %parts << %part }
          {% end %}
        {% end %}
        settings.command = %parts
      {% end %}
    end

    # :nodoc:
    def self.command_parts(part : String | Path | Symbol) : Array(Setting(String))
      [Setting(String).new(part.to_s)]
    end

    # :ditto:
    def self.command_parts(parts : Array) : Array(Setting(String))
      parts.map { |part| Setting(String).new(part.to_s) }
    end

    # Sets the transport that carries the server's JSON-RPC messages, for
    # servers reached neither over Streamable HTTP nor over stdio: an
    # `MCP::Transport`, or a block or method name that returns one.
    #
    #     transport { Tunnel.new(device) }
    macro transport(value = nil, &block)
      {% if block %}
        {% id = "#{block.line_number}_#{block.column_number}" %}
        __setting_method(transport, -> { {{ block.body }} }, ::CrystalLLM::MCP::Transport, {{ id }})
        settings.transport = __setting(transport, -> { {{ block.body }} }, ::CrystalLLM::MCP::Transport, {{ id }})
      {% elsif value.is_a?(NilLiteral) %}
        settings.transport
      {% else %}
        __setting_method(transport, {{ value }}, ::CrystalLLM::MCP::Transport)
        settings.transport = __setting(transport, {{ value }}, ::CrystalLLM::MCP::Transport)
      {% end %}
    end

    # Sets the working directory for a stdio server's process.
    macro directory(value = nil, &block)
      {% if block %}
        {% id = "#{block.line_number}_#{block.column_number}" %}
        __setting_method(directory, -> { {{ block.body }} }, ::String, {{ id }})
        settings.directory = __setting(directory, -> { {{ block.body }} }, ::String, {{ id }})
      {% elsif value.is_a?(NilLiteral) %}
        settings.directory.try(&.literal)
      {% else %}
        __setting_method(directory, {{ value }}, ::String)
        settings.directory = __setting(directory, {{ value }}, ::String)
      {% end %}
    end

    # Adds environment variables for a stdio server's process, which inherits
    # only a short list of safe variables from the application. Values
    # override inherited ones and may be Proc literals or method names, read
    # each time the process starts.
    #
    #     env "NODE_ENV": "production", "API_KEY": -> { user.try(&.api_key).to_s }
    macro env(**variables)
      {% if variables.empty? %}
        settings.env
      {% else %}
        {% for key, value in variables %}
          __setting_method(env_{{ key.id.gsub(/[^A-Za-z0-9_]/, "_") }}, {{ value }}, ::String)
          settings.env[{{ key.id.stringify }}] =
            __setting(env_{{ key.id.gsub(/[^A-Za-z0-9_]/, "_") }}, {{ value }}, ::String)
        {% end %}
      {% end %}
    end

    # Adds an HTTP header sent with every request to the server. Pass the
    # value, a method name, or a block.
    #
    #     header "X-MCP-Toolsets", "issues,pull_requests"
    #     header("X-Account") { user.try(&.account_id).to_s }
    macro header(name, value = nil, &block)
      {% tag = "header_#{name.id.gsub(/[^A-Za-z0-9_]/, "_")}".id %}
      {% if block %}
        {% id = "#{block.line_number}_#{block.column_number}" %}
        __setting_method({{ tag }}, -> { {{ block.body }} }, ::String, {{ id }})
        settings.headers[{{ name }}.to_s] = __setting({{ tag }}, -> { {{ block.body }} }, ::String, {{ id }})
      {% else %}
        __setting_method({{ tag }}, {{ value }}, ::String)
        settings.headers[{{ name }}.to_s] = __setting({{ tag }}, {{ value }}, ::String)
      {% end %}
    end

    # Returns the headers declared with `header`.
    #
    # :nodoc:
    def self.headers : Hash(String, Setting(String))
      settings.headers
    end

    # Sets the bearer token sent in the Authorization header. Pass the token,
    # a method name, or a block.
    #
    #     bearer_token ENV["LINEAR_API_KEY"]
    #     bearer_token { user.try(&.linear_token) }
    macro bearer_token(value = nil, &block)
      {% if block %}
        {% id = "#{block.line_number}_#{block.column_number}" %}
        __setting_method(bearer_token, -> { {{ block.body }} }, ::String?, {{ id }})
        settings.bearer_token = __setting(bearer_token, -> { {{ block.body }} }, ::String?, {{ id }})
      {% elsif value.is_a?(NilLiteral) %}
        settings.bearer_token
      {% else %}
        __setting_method(bearer_token, {{ value }}, ::String?)
        settings.bearer_token = __setting(bearer_token, {{ value }}, ::String?)
      {% end %}
    end

    # Authorizes requests with OAuth, as the MCP authorization spec describes.
    # CrystalLLM discovers the server's authorization server and registers
    # itself unless you pass the *client_id* and *client_secret* of an app you
    # registered. Those only go to the authorization server they were first
    # used with. *owner* names whose credentials these are, usually an input.
    # *scopes* overrides the scopes the server asks for.
    #
    #     oauth owner: :user
    #     oauth owner: :user, client_id: ENV["SLACK_CLIENT_ID"], client_secret: ENV["SLACK_CLIENT_SECRET"]
    #
    # Send the user to `MCP#authorization_url`, then pass the callback's
    # parameters to `MCP#authorize`. Servers that require DPoP get tokens
    # bound to a key that CrystalLLM keeps with the credentials.
    #
    # `grant: :client_credentials` connects your app as itself, with no user.
    # *private_key*, a PEM string, signs a short-lived assertion in place of
    # *client_secret*, for any app you registered. *assertion* presents a JWT
    # your platform issued with the JWT bearer grant; a Proc literal or method
    # name is read for every token. *identity_provider* exchanges the user's
    # ID token at their company's identity provider: pass its `issuer`, your
    # app's `client_id` and `client_secret` there, and the user's `id_token`;
    # values may be Proc literals or method names. *authorization_params*
    # adds query parameters to `MCP#authorization_url`; the ones CrystalLLM
    # sets itself raise ArgumentError.
    macro oauth(owner = nil, scopes = nil, client_id = nil, client_secret = nil, grant = nil, private_key = nil,
                assertion = nil, identity_provider = nil, authorization_params = nil)
      {% if owner.is_a?(SymbolLiteral) %}
        # :nodoc:
        def __mcp_oauth_owner : ::String?
          ::CrystalLLM::MCP.owner_key({{ owner.id }})
        end
      {% elsif owner.is_a?(ProcLiteral) %}
        # :nodoc:
        def __mcp_oauth_owner : ::String?
          ::CrystalLLM::MCP.owner_key(begin
            {{ owner.body }}
          end)
        end
      {% end %}
      __setting_method(oauth_client_id, {{ client_id }}, ::String?)
      __setting_method(oauth_client_secret, {{ client_secret }}, ::String?)
      __setting_method(oauth_private_key, {{ private_key }}, ::String?)
      __setting_method(oauth_assertion, {{ assertion }}, ::String?)
      {% if identity_provider.is_a?(HashLiteral) || identity_provider.is_a?(NamedTupleLiteral) %}
        {% for key, value in identity_provider %}
          __setting_method(oauth_identity_provider_{{ key.id }}, {{ value }}, ::String?)
        {% end %}
      {% end %}
      {% if authorization_params.is_a?(HashLiteral) || authorization_params.is_a?(NamedTupleLiteral) %}
        {% for key, value in authorization_params %}
          __setting_method(oauth_authorization_param_{{ key.id }}, {{ value }}, ::String)
        {% end %}
      {% end %}
      settings.oauth = ::CrystalLLM::MCP::OAuthSettings.new(
        {% if owner.is_a?(SymbolLiteral) || owner.is_a?(ProcLiteral) %}
          owner: ::CrystalLLM::MCP::Setting(::String?).new(->(%mcp : ::CrystalLLM::MCP) {
            %mcp.as({{ @type }}).__mcp_oauth_owner.as(::String?)
          }),
        {% elsif !owner.is_a?(NilLiteral) %}
          owner: ::CrystalLLM::MCP::Setting(::String?).new(::CrystalLLM::MCP.owner_key({{ owner }})),
        {% end %}
        scopes: ::CrystalLLM::MCP.scope_list({{ scopes }}),
        client_id: __setting(oauth_client_id, {{ client_id }}, ::String?),
        client_secret: __setting(oauth_client_secret, {{ client_secret }}, ::String?),
        grant: {{ grant }},
        private_key: __setting(oauth_private_key, {{ private_key }}, ::String?),
        assertion: __setting(oauth_assertion, {{ assertion }}, ::String?),
        {% if identity_provider.is_a?(HashLiteral) || identity_provider.is_a?(NamedTupleLiteral) %}
          identity_provider: {
            {% for key, value in identity_provider %}
              {{ key.id.stringify }} => __setting(oauth_identity_provider_{{ key.id }}, {{ value }}, ::String?),
            {% end %}
          } of ::String => ::CrystalLLM::MCP::Setting(::String?),
        {% elsif !identity_provider.is_a?(NilLiteral) %}
          identity_provider: ::CrystalLLM::MCP.identity_provider_settings({{ identity_provider }}),
        {% end %}
        {% if authorization_params.is_a?(HashLiteral) || authorization_params.is_a?(NamedTupleLiteral) %}
          authorization_params: {
            {% for key, value in authorization_params %}
              {{ key.id.stringify }} => __setting(oauth_authorization_param_{{ key.id }}, {{ value }}, ::String),
            {% end %}
          } of ::String => ::CrystalLLM::MCP::Setting(::String),
        {% elsif !authorization_params.is_a?(NilLiteral) %}
          authorization_params: ::CrystalLLM::MCP.authorization_params_settings({{ authorization_params }}),
        {% end %}
      )
    end

    # :nodoc:
    def self.scope_list(scopes : Nil) : Nil
    end

    # :ditto:
    def self.scope_list(scopes : String | Symbol) : Array(String)
      [scopes.to_s]
    end

    # :ditto:
    def self.scope_list(scopes : Array | Tuple) : Array(String)
      scopes.map(&.to_s).to_a
    end

    # :nodoc:
    def self.oauth_settings : OAuthSettings?
      settings.oauth
    end

    # The String an OAuth owner is stored under: its `to_gid` when it has one,
    # as ruby_llm's Rails integration keys it, or its `to_s`.
    #
    # :nodoc:
    def self.owner_key(owner) : String?
      return if owner.nil?
      return owner.to_gid.to_s if owner.responds_to?(:to_gid)

      owner.to_s
    end

    # :nodoc:
    def self.identity_provider_settings(values : Hash | NamedTuple) : Hash(String, Setting(String?))
      settings = {} of String => Setting(String?)
      values.each { |key, value| settings[key.to_s] = Setting(String?).new(value.as(String?)) }
      settings
    end

    # :nodoc:
    def self.authorization_params_settings(values : Hash | NamedTuple) : Hash(String, Setting(String))
      settings = {} of String => Setting(String)
      values.each { |key, value| settings[key.to_s] = Setting(String).new(value.to_s) }
      settings
    end

    # Sets how many seconds a request to the server may take. Defaults to the
    # configured `request_timeout`. Over HTTP, each message the server sends
    # while it works, such as progress, starts the time again.
    #
    #     timeout 30
    def self.timeout(seconds : Number) : Float64
      settings.timeout = seconds.to_f64
    end

    # :ditto:
    def self.timeout : Float64?
      settings.timeout
    end

    # Declares named inputs. Instances take them as keywords and read them as
    # methods, so blocks such as a `bearer_token` can use them. Called with no
    # arguments, returns the declared names.
    #
    #     inputs user : User, team : String
    macro inputs(*names)
      {% if names.empty? %}
        settings.input_names
      {% else %}
        settings.input_names = [
          {% for input in names %}
            {% if input.is_a?(TypeDeclaration) %}{{ input.var.stringify }},{% else %}{{ input.id.stringify }},{% end %}
          {% end %}
        ] of ::String
        {% for input in names %}
          {% if input.is_a?(TypeDeclaration) %}
            # The value of the `{{ input.var }}` input, or nil.
            def {{ input.var }} : {{ input.type }}?
              value = input_value({{ input.var.stringify }})
              case value
              when Nil then nil
              when {{ input.type }} then value
              else raise TypeCastError.new("The {{ input.var }} input is not a {{ input.type }}")
              end
            end
          {% else %}
            # The value of the `{{ input.id }}` input, or nil.
            def {{ input.id }}
              input_value({{ input.id.stringify }})
            end
          {% end %}
        {% end %}
      {% end %}
    end

    # Returns the declared input names.
    #
    # :nodoc:
    def self.inputs : Array(String)
      settings.input_names
    end

    # Limits the tools the model sees to the named server tools.
    #
    #     only :search_issues, :get_issue
    def self.only(*names : String | Symbol) : Array(String)?
      settings.only = names.map(&.to_s).to_a
    end

    # :ditto:
    def self.only : Array(String)?
      settings.only
    end

    # Hides the named server tools from the model.
    #
    #     except :delete_repository
    def self.except(*names : String | Symbol) : Array(String)
      settings.except = names.map(&.to_s).to_a
    end

    # :ditto:
    def self.except : Array(String)
      settings.except
    end

    # Prefixes the names of the server's tools, so tools from servers that
    # share names can join one chat. Tools renamed with `tool` keep the name
    # you gave them.
    #
    #     prefix :github # search_issues becomes github_search_issues
    def self.prefix(value : String | Symbol) : String
      settings.prefix = value.to_s
    end

    # :ditto:
    def self.prefix : String?
      settings.prefix
    end

    # Shapes a server tool, or adds one of your own.
    #
    # Given a server tool's name, *as* renames it, *description* rewrites
    # what the model reads, and *fixed_arguments* removes arguments from the
    # model's view and always sends your values, which may be Proc literals.
    # *wrap* names a method that receives the server's Result and the call's
    # arguments and returns what the model sees:
    #
    #     tool :search_files, as: :drive_search, description: "Search the user's Drive"
    #     tool :search_issues, fixed_arguments: {owner: "crmne", repo: "ruby_llm"}
    #     tool :read_file, wrap: :extract_text
    #
    # Given a Tool class, adds it next to the server's tools. The tool is
    # created with this MCP when its `initialize` takes an argument, so it
    # can call the server:
    #
    #     tool SearchWithPreviews
    macro tool(tool, as rename = nil, description = nil, fixed_arguments = nil, wrap = nil)
      {% if tool.is_a?(Path) || tool.is_a?(Generic) %}
        settings.added_tools << ->(%mcp : ::CrystalLLM::MCP) {
          ::CrystalLLM::MCP.build_tool({{ tool }}, %mcp.as({{ @type }})).as(::CrystalLLM::Tool)
        }
      {% else %}
        {% if fixed_arguments.is_a?(HashLiteral) || fixed_arguments.is_a?(NamedTupleLiteral) %}
          {% for key, value in fixed_arguments %}
            {% if value.is_a?(ProcLiteral) %}
              # :nodoc:
              def __mcp_fixed_{{ tool.id }}_{{ key.id }} : ::JSON::Any
                ::CrystalLLM::Support::JSONValue.any(begin
                  {{ value.body }}
                end)
              end
            {% end %}
          {% end %}
        {% end %}
        {% if wrap.is_a?(SymbolLiteral) %}
          # :nodoc:
          def __mcp_wrap_{{ tool.id }}(result : ::CrystalLLM::MCP::Result,
                                       arguments : ::Hash(::String, ::JSON::Any)) : ::CrystalLLM::ToolResult
            ::CrystalLLM::Tool.result({{ wrap.id }}(result, arguments))
          end
        {% elsif wrap.is_a?(ProcLiteral) %}
          # :nodoc:
          def __mcp_wrap_{{ tool.id }}({{ wrap.args[0].name.id }} : ::CrystalLLM::MCP::Result,
                                       {{ (wrap.args[1] ? wrap.args[1].name : "_arguments").id }} : ::Hash(::String, ::JSON::Any)) : ::CrystalLLM::ToolResult
            ::CrystalLLM::Tool.result(begin
              {{ wrap.body }}
            end)
          end
        {% end %}
        %options = ::CrystalLLM::MCP::ToolOptions.new
        {% unless rename.is_a?(NilLiteral) %}%options.rename = {{ rename }}.to_s{% end %}
        {% unless description.is_a?(NilLiteral) %}%options.description = {{ description }}{% end %}
        {% if fixed_arguments.is_a?(HashLiteral) || fixed_arguments.is_a?(NamedTupleLiteral) %}
          %fixed = {} of ::String => ::CrystalLLM::MCP::Setting(::JSON::Any)
          {% for key, value in fixed_arguments %}
            {% if value.is_a?(ProcLiteral) %}
              %fixed[{{ key.id.stringify }}] = ::CrystalLLM::MCP::Setting(::JSON::Any).new(->(%mcp : ::CrystalLLM::MCP) {
                %mcp.as({{ @type }}).__mcp_fixed_{{ tool.id }}_{{ key.id }}
              })
            {% else %}
              %fixed[{{ key.id.stringify }}] = ::CrystalLLM::MCP::Setting(::JSON::Any).new(
                ::CrystalLLM::Support::JSONValue.any({{ value }}))
            {% end %}
          {% end %}
          %options.fixed_arguments = %fixed
        {% elsif !fixed_arguments.is_a?(NilLiteral) %}
          %options.fixed_arguments = ::CrystalLLM::MCP.fixed_argument_settings({{ fixed_arguments }})
        {% end %}
        {% if wrap.is_a?(SymbolLiteral) || wrap.is_a?(ProcLiteral) %}
          %options.wrap = ->(%mcp : ::CrystalLLM::MCP, %result : ::CrystalLLM::MCP::Result,
                             %arguments : ::Hash(::String, ::JSON::Any)) {
            %mcp.as({{ @type }}).__mcp_wrap_{{ tool.id }}(%result, %arguments).as(::CrystalLLM::ToolResult)
          }
        {% end %}
        settings.named_tools << { {{ tool }}.to_s, %options }
      {% end %}
    end

    # :nodoc:
    def self.fixed_argument_settings(values : Hash | NamedTuple) : Hash(String, Setting(JSON::Any))
      settings = {} of String => Setting(JSON::Any)
      values.each { |key, value| settings[key.to_s] = Setting(JSON::Any).new(Support::JSONValue.any(value)) }
      settings
    end

    # Builds a Tool class given to `tool`: with the MCP when its constructor
    # takes an argument.
    #
    # :nodoc:
    def self.build_tool(tool : T.class, mcp) : CrystalLLM::Tool forall T
      {% begin %}
        {% takes_mcp = false %}
        {% for type in [T] + T.ancestors %}
          {% for method in type.methods.select { |method| method.name == "initialize" } %}
            {% takes_mcp = true if method.args.size > 0 && method.args[0].default_value.is_a?(Nop) %}
          {% end %}
        {% end %}
        {% if takes_mcp %}
          tool.new(mcp)
        {% else %}
          tool.new
        {% end %}
      {% end %}
    end

    # Pauses the named server tools for approval before they run, using the
    # flow of `Tool.requires_approval`. Without names, every tool needs
    # approval. *if* takes a predicate of MCP::Tool as a Symbol, or a Proc
    # literal that receives the tool:
    #
    #     requires_approval :create_issue, :merge_pull_request
    #     requires_approval if: :destructive?
    macro requires_approval(*names, if condition = nil)
      {% if condition.is_a?(ProcLiteral) %}
        {% name = "__mcp_approval_#{condition.line_number}_#{condition.column_number}".id %}
        # :nodoc:
        def {{ name }}({{ (condition.args.empty? ? "_tool" : condition.args[0].name).id }} : ::CrystalLLM::MCP::Tool) : ::Bool
          !!begin
            {{ condition.body }}
          end
        end
      {% end %}
      settings.approvals << {
        ([{% for tool_name in names %}{{ tool_name }}.to_s,{% end %}] of ::String),
        {% if condition.is_a?(SymbolLiteral) %}
          ->(%mcp : ::CrystalLLM::MCP, %tool : ::CrystalLLM::MCP::Tool) { !!%tool.{{ condition.id }} },
        {% elsif condition.is_a?(ProcLiteral) %}
          ->(%mcp : ::CrystalLLM::MCP, %tool : ::CrystalLLM::MCP::Tool) { %mcp.as({{ @type }}).{{ name }}(%tool) },
        {% elsif condition.is_a?(NilLiteral) %}
          nil,
        {% else %}
          {% raise "requires_approval takes if: a predicate name or a Proc literal" %}
        {% end %}
      }.as({Array(String), Proc(::CrystalLLM::MCP, ::CrystalLLM::MCP::Tool, Bool)?})
    end

    # :nodoc:
    def self.approvals : Array({Array(String), Proc(MCP, MCP::Tool, Bool)?})
      settings.approvals
    end

    # Keeps the named server tools out of the model's context until the
    # provider's tool search loads them. Without names, every tool of the
    # server is deferred. `Chat#with_mcp` with *defer* overrides it per chat.
    #
    #     defer :search_code, :list_workflows
    #     defer
    def self.defer(*names : String | Symbol) : Array(Array(String))
      settings.deferrals << names.map(&.to_s).to_a
      settings.deferrals
    end

    # :ditto:
    def self.defer : Array(Array(String))
      settings.deferrals << [] of String
      settings.deferrals
    end

    # :nodoc:
    def self.deferrals : Array(Array(String))
      settings.deferrals
    end

    # Registers a callback for the progress the server reports while it works
    # on a request. Pass a method name or a block; either runs on the MCP
    # instance with a Progress. In a chat, the progress of a tool call also
    # reaches `Chat#after_tool_progress`.
    #
    #     after_progress :broadcast_progress
    #     after_progress { |progress| puts progress.message }
    macro after_progress(method = nil, &block)
      {% raise "after_progress takes a method name or a block" if method && block %}
      {% if block %}
        __callback(after_progress, ->({{ (block.args[0] || "_argument").id }} : ::CrystalLLM::Progress) { {{ block.body }} }, ::CrystalLLM::Progress,
          {{ "#{block.line_number}_#{block.column_number}" }})
      {% else %}
        __callback(after_progress, {{ method }}, ::CrystalLLM::Progress)
      {% end %}
    end

    # Registers a callback for the changes the server announces. Pass a
    # method name or a block; either runs on the MCP instance with what
    # changed: "tools", "prompts", or "resources" when the server's list of
    # them changes, the MCP::Resource whose content changed, or the MCP::Task
    # whose status changed. CrystalLLM has already forgotten the old tools
    # when "tools" arrives.
    #
    #     after_change :refresh
    #     after_change { |change| Cache.delete("handbook/tools") if change == "tools" }
    #
    # Servers that predate 2026-07-28 announce changes as they answer a
    # request; the callback runs once the request is answered. Newer servers
    # announce them only while the MCP listens; see `#listen`. Changes made
    # while a listener reconnects are lost, so once it is back, the callback
    # runs for everything it listens to.
    macro after_change(method = nil, &block)
      {% raise "after_change takes a method name or a block" if method && block %}
      {% if block %}
        __callback(after_change, ->({{ (block.args[0] || "_argument").id }} : ::CrystalLLM::MCP::Change) { {{ block.body }} }, ::CrystalLLM::MCP::Change,
          {{ "#{block.line_number}_#{block.column_number}" }})
      {% else %}
        __callback(after_change, {{ method }}, ::CrystalLLM::MCP::Change)
      {% end %}
    end

    # Sets the kinds of questions the server may ask the person (see
    # Question): "form", for values, "url", to visit a page, or both, the
    # default. Pass `false` when your app cannot show them to anyone, so a
    # call never waits on an answer that will not come. CrystalLLM declines
    # questions of other kinds, and asks to visit anything but a web page (an
    # http or https address), so a link to the page can't run script in your
    # app. Called with no arguments, returns the accepted kinds.
    #
    #     input_requests false
    #     input_requests :url
    def self.input_requests(*kinds : String | Symbol | Bool | Nil) : Array(String)
      settings.input_requests = input_request_kinds(kinds.to_a)
    end

    # :ditto:
    def self.input_requests : Array(String)
      settings.accepted_input_requests
    end

    # :ditto:
    def self.input_requests(kinds : Array) : Array(String)
      settings.input_requests = input_request_kinds(kinds)
    end

    # Ruby's `(kinds.flatten - [false, nil]).map(&:to_sym)`, checked.
    #
    # :nodoc:
    def self.input_request_kinds(kinds : Array) : Array(String)
      names = [] of String
      kinds.each do |kind|
        case kind
        when Array      then names.concat(input_request_kinds(kind))
        when Nil, false then nil
        else                 names << kind.to_s
        end
      end
      unknown = names - INPUT_REQUESTS
      raise ArgumentError.new("Unknown input requests: #{unknown.join(", ")}") unless unknown.empty?

      names
    end

    # Registers a callback for the server's questions to the person. Pass a
    # method name or a block; either runs on the MCP instance with a Question
    # to answer or decline. In a chat, a question no callback answers pauses
    # the tool call; see `Chat#pending_questions`. Answer only the questions
    # you recognize: an answer a question can't take raises ArgumentError
    # from the call.
    #
    #     before_input_request :ask_operator
    #     before_input_request { |question| question.decline if question.url? }
    macro before_input_request(method = nil, &block)
      {% raise "before_input_request takes a method name or a block" if method && block %}
      {% if block %}
        __callback(before_input_request, ->({{ (block.args[0] || "_argument").id }} : ::CrystalLLM::Question) { {{ block.body }} }, ::CrystalLLM::Question,
          {{ "#{block.line_number}_#{block.column_number}" }})
      {% else %}
        __callback(before_input_request, {{ method }}, ::CrystalLLM::Question)
      {% end %}
    end

    # Declares an extension to the protocol that your app supports, so
    # servers can use it. *settings* belong to the extension and go to the
    # server as written. Extensions are named with a vendor prefix.
    #
    #     extension "com.example/audit", level: "full"
    #
    # CrystalLLM implements four extensions you declare by name. With `:apps`,
    # MCP Apps, tools come with a UI your app renders next to their results,
    # and tools that only a UI may call stay out of chats; see
    # `MCP::Tool#visibility`. With `:tasks`, a server may run a long tool call
    # in the background; see MCP::Task. With `:events`, a server tells your
    # app what happens on it; see MCP::EventType. With `:skills`, the server
    # knows your app reads its skills; see MCP::Skill. `#skills` works without
    # it on servers that serve skills to every client.
    #
    #     extension :apps
    #     extension :tasks
    #     extension :events
    #     extension :skills
    #
    # Raises ArgumentError for a name without a vendor prefix, or a Symbol
    # CrystalLLM does not know.
    def self.extension(name : String | Symbol, **settings) : Hash(String, Hash(String, JSON::Any))
      extension(name, Support::JSONValue.object(**settings))
    end

    # :ditto:
    def self.extension(name : String | Symbol, settings : Hash(String, JSON::Any)) : Hash(String, Hash(String, JSON::Any))
      identifier, defaults = extension_identifier(name)
      self.settings.extensions = self.settings.extensions.merge({identifier => defaults.merge(settings)})
    end

    # :nodoc:
    def self.extensions : Hash(String, Hash(String, JSON::Any))
      settings.extensions
    end

    # Asks the server for the log messages it writes while it works on a
    # request, at *level* and above, and writes them to the CrystalLLM logger.
    # The levels are the protocol's, from "debug" through "info", "notice",
    # "warning", "error", "critical", and "alert" to "emergency". Without a
    # level, servers send no log messages. Called with no argument, returns
    # the level.
    #
    #     log_level :warning
    #
    # Raises ArgumentError for a level the protocol does not define.
    def self.log_level(level : String | Symbol) : String
      raise ArgumentError.new("Unknown MCP log level: #{level}") unless LOG_LEVELS.includes?(level.to_s)

      settings.log_level = level.to_s
    end

    # :ditto:
    def self.log_level : String?
      settings.log_level
    end

    # :nodoc:
    def self.default_name : String?
      settings.name
    end

    # :nodoc:
    def self.derived_name? : Bool
      settings.derived_name?
    end

    # :nodoc:
    def self.endpoint : String
      settings.endpoint
    end

    # Builds the settings of an MCP from keywords, as `CrystalLLM.mcp` does,
    # where ruby_llm builds an anonymous class. Their `new` builds the MCP.
    #
    # :nodoc:
    def self.define(*, name : String? = nil, headers = {} of String => String, env = {} of String => String,
                    oauth = nil, extensions = nil, allow_http : Bool = false, **settings) : Definition
      definition = Settings.new
      unknown = settings.keys.map(&.to_s).to_a - INLINE_SETTINGS
      raise ArgumentError.new("Unknown MCP settings: #{unknown.join(", ")}") unless unknown.empty?
      raise ArgumentError.new("An MCP with a transport needs a name") if !settings[:transport]?.nil? && name.nil?

      settings.each { |setting, value| define_setting(definition, setting.to_s, value) }
      definition.allow_http = allow_http
      headers.each { |header_name, value| definition.headers[header_name.to_s] = Setting(String).new(value.to_s) }
      define_extensions(definition, extensions)
      env.each { |key, value| definition.env[key.to_s] = Setting(String).new(value.to_s) }
      define_oauth(definition, oauth)
      definition.default_name = name if name
      definition
    end

    private def self.define_setting(definition : Settings, setting : String, value) : Nil
      return if value.nil?

      case setting
      when "url"          then definition.url = string_setting(value)
      when "command"      then definition.command = command_setting(value)
      when "transport"    then definition.transport = transport_setting(value)
      when "bearer_token" then definition.bearer_token = token_setting(value)
      when "directory"    then definition.directory = string_setting(value)
      when "timeout"      then definition.timeout = timeout_setting(value)
      when "prefix"       then definition.prefix = value.to_s
      when "input_requests"
        definition.input_requests = inline_input_requests(value)
      when "log_level"
        level = value.to_s
        raise ArgumentError.new("Unknown MCP log level: #{level}") unless LOG_LEVELS.includes?(level)

        definition.log_level = level
      end
    end

    private def self.string_setting(value : Proc) : Setting(String)
      Setting(String).new(-> { value.call.to_s })
    end

    private def self.string_setting(value) : Setting(String)
      Setting(String).new(value.to_s)
    end

    private def self.token_setting(value : Proc) : Setting(String?)
      Setting(String?).new(-> { value.call.try(&.to_s).as(String?) })
    end

    private def self.token_setting(value) : Setting(String?)
      Setting(String?).new(value.to_s.as(String?))
    end

    private def self.transport_setting(value : Transport) : Setting(Transport)
      Setting(Transport).new(value.as(Transport))
    end

    private def self.transport_setting(value : Proc) : Setting(Transport)
      Setting(Transport).new(Proc(Transport).new do
        transport = value.call
        transport.is_a?(Transport) ? transport : raise ArgumentError.new("An MCP transport is a CrystalLLM::MCP::Transport")
      end)
    end

    private def self.transport_setting(value) : NoReturn
      raise ArgumentError.new("An MCP transport is a CrystalLLM::MCP::Transport")
    end

    private def self.command_setting(value : Array | Tuple) : Array(Setting(String))
      value.map { |part| string_setting(part) }.to_a
    end

    private def self.command_setting(value) : Array(Setting(String))
      [string_setting(value)]
    end

    private def self.timeout_setting(value : Number) : Float64
      value.to_f64
    end

    private def self.timeout_setting(value) : NoReturn
      raise ArgumentError.new("An MCP timeout is a number of seconds")
    end

    private def self.inline_input_requests(value) : Array(String)
      input_request_kinds(value.is_a?(Array) ? value : [value])
    end

    private def self.define_extensions(definition : Settings, extensions : Nil) : Nil
    end

    private def self.define_extensions(definition : Settings, extensions : String | Symbol) : Nil
      identifier, defaults = extension_identifier(extensions)
      definition.extensions = definition.extensions.merge({identifier => defaults})
    end

    private def self.define_extensions(definition : Settings, extensions : Array | Tuple) : Nil
      extensions.each { |name| define_extensions(definition, name) }
    end

    private def self.define_extensions(definition : Settings, extensions : Hash | NamedTuple) : Nil
      extensions.each do |name, options|
        identifier, defaults = extension_identifier(name.is_a?(Symbol) ? name : name.to_s)
        given = options.nil? ? {} of String => JSON::Any : (Support::JSONValue.any(options).as_h? || {} of String => JSON::Any)
        definition.extensions = definition.extensions.merge({identifier => defaults.merge(given)})
      end
    end

    private def self.define_oauth(definition : Settings, oauth : Nil | Bool) : Nil
      definition.oauth = OAuthSettings.new if oauth == true
    end

    private def self.define_oauth(definition : Settings, oauth : Hash | NamedTuple) : Nil
      options = {} of String => JSON::Any
      owner = nil.as(String?)
      oauth.each do |key, value|
        if key.to_s == "owner"
          owner = owner_key(value)
        else
          options[key.to_s] = oauth_option(value)
        end
      end
      string = ->(name : String) { Support::JSONValue.string?(options[name]?) }
      scopes = options["scopes"]?.try { |value| value.as_s?.try { |scope| [scope] } || Support::JSONValue.strings(value) }
      identity = Support::JSONValue.hash?(options["identity_provider"]?).try do |provider|
        provider.to_h { |key, value| {key, Setting(String?).new(Support::JSONValue.string?(value))} }
      end
      params = Support::JSONValue.hash?(options["authorization_params"]?).try do |values|
        values.to_h { |key, value| {key, Setting(String).new(value.as_s? || value.to_json)} }
      end
      definition.oauth = OAuthSettings.new(
        owner: owner.try { |key| Setting(String?).new(key.as(String?)) },
        scopes: scopes,
        client_id: string.call("client_id").try { |value| Setting(String?).new(value.as(String?)) },
        client_secret: string.call("client_secret").try { |value| Setting(String?).new(value.as(String?)) },
        grant: string.call("grant"),
        private_key: string.call("private_key").try { |value| Setting(String?).new(value.as(String?)) },
        assertion: string.call("assertion").try { |value| Setting(String?).new(value.as(String?)) },
        identity_provider: identity,
        authorization_params: params,
      )
    end

    # An option of `oauth:`, as JSON. One overload per kind of value, since
    # the values of a NamedTuple reach it as a union, which
    # `Support::JSONValue.any` can't take. An owner reaches it too, though
    # its key is read with `owner_key`.
    private def self.oauth_option(value : Array) : JSON::Any
      JSON::Any.new(value.map { |item| Support::JSONValue.any(item) })
    end

    # :ditto:
    private def self.oauth_option(value : Tuple) : JSON::Any
      JSON::Any.new(value.to_a.map { |item| Support::JSONValue.any(item) })
    end

    # :ditto:
    private def self.oauth_option(value : Hash) : JSON::Any
      Support::JSONValue.any(value)
    end

    # :ditto:
    private def self.oauth_option(value : NamedTuple) : JSON::Any
      Support::JSONValue.any(value)
    end

    # :ditto:
    private def self.oauth_option(value : JSON::Any) : JSON::Any
      value
    end

    # :ditto:
    private def self.oauth_option(value : String) : JSON::Any
      JSON::Any.new(value)
    end

    # :ditto:
    private def self.oauth_option(value : Symbol) : JSON::Any
      JSON::Any.new(value.to_s)
    end

    # :ditto:
    private def self.oauth_option(value : Bool) : JSON::Any
      JSON::Any.new(value)
    end

    # :ditto:
    private def self.oauth_option(value : Nil) : JSON::Any
      JSON::Any.new(nil)
    end

    # :ditto:
    private def self.oauth_option(value) : JSON::Any
      JSON::Any.new(value.to_s)
    end

    private def self.extension_identifier(name : Symbol) : {String, Hash(String, JSON::Any)}
      case name
      when :apps
        {Apps::EXTENSION, {"mimeTypes" => JSON::Any.new([JSON::Any.new(Apps::MIME_TYPE)])}}
      when :tasks
        {"io.modelcontextprotocol/tasks", {} of String => JSON::Any}
      when :events
        {EventType::EXTENSION, {} of String => JSON::Any}
      when :skills
        {MCP::Skill::EXTENSION, {} of String => JSON::Any}
      else
        raise ArgumentError.new("Unknown MCP extension: #{name}")
      end
    end

    private def self.extension_identifier(name : String) : {String, Hash(String, JSON::Any)}
      return {name, {} of String => JSON::Any} if name.includes?('/')

      raise ArgumentError.new("MCP extensions are named with a vendor prefix, such as com.example/#{name}")
    end

    # :nodoc:
    def self.string_values(**values) : Hash(String, String)
      result = {} of String => String
      values.each { |key, value| result[key.to_s] = value.to_s }
      result
    end

    @context : Context?
    @inputs : Hash(String, Input)
    @tools : Array(CrystalLLM::Tool)? = nil
    @server_tools : Array(Hash(String, JSON::Any))? = nil
    @tool_changes : Int32 = 0
    @client : Client? = nil
    @event_types : Array(EventType)? = nil
    @listener : Listener? = nil
    @oauth : OAuth? = nil
    @challenge : OAuth::Challenge? = nil

    # Creates an MCP. Keywords are the values of the declared `inputs`. Pass a
    # Context as *context* to connect with its configuration: its
    # `http_proxy`, `ssl`, and `request_timeout` apply to the server's
    # requests and to its OAuth requests.
    #
    #     Linear.new(user: current_user)
    #     Linear.new(user: current_user, context: CrystalLLM.context { |config| config.http_proxy = proxy })
    #
    # Raises ArgumentError for keywords that are not declared inputs.
    def initialize(*, context : Context? = nil, **inputs)
      @context = context
      @inputs = {} of String => Input
      inputs.each { |name, value| @inputs[name.to_s] = InputValue.new(value) }
      unknown = @inputs.keys - settings.input_names
      raise ArgumentError.new("Unknown MCP inputs: #{unknown.join(", ")}") unless unknown.empty?
    end

    # The settings this MCP connects with: its class's.
    def settings : Settings
      self.class.settings
    end

    # :nodoc:
    protected def input_value(name : String)
      @inputs[name]?.try(&.value)
    end

    # Returns the name that identifies this MCP in a chat, derived from the
    # class name.
    #
    #     GoogleDrive.new.name # => "google_drive"
    def name : String
      settings.name.to_s
    end

    # Returns the server's tools, shaped by `only`, `except`, and `tool`,
    # followed by the Tool classes added with `tool`. The server's list is
    # fetched once, and again after the server says it changed or answers a
    # call with an error because the tool is gone.
    #
    # The list includes the tools of an MCP App that only its UI may call,
    # whose `MCP::Tool#visibility` leaves out "model". Chats never offer those
    # to the model.
    #
    # Raises ConfigurationError when a declaration names a tool the server
    # does not offer.
    def tools : Array(CrystalLLM::Tool)
      @tools.try { |tools| return tools }

      changes = @tool_changes
      definitions = server_tools
      check_declared_tools(definitions)
      tools = definitions.compact_map { |definition| shape(definition).as(CrystalLLM::Tool?) } + added_tools
      @tools = tools if changes == @tool_changes
      tools
    end

    # :nodoc:
    def tools_listed? : Bool
      !@tools.nil?
    end

    # Calls the server tool *name* with *arguments* and returns an
    # MCP::Result. Every server tool is also a method:
    #
    #     linear.call(:list_issues, query: "bug")
    #     linear.list_issues(query: "bug")
    #
    # When the server runs the call as a task, waits for it the way
    # `MCP::Task#wait` does, and cancels it if waiting fails.
    #
    # Raises MCP::Error when the server answers with a protocol error. A tool
    # that fails returns a Result whose `error?` is true.
    def call(name : String | Symbol, **arguments) : Result
      call(name, Support::JSONValue.object(**arguments))
    end

    # :ditto:
    def call(name : String | Symbol, arguments : Hash(String, JSON::Any)) : Result
      params = {"name" => JSON::Any.new(name.to_s), "arguments" => JSON::Any.new(arguments)}
      outcome = call_tool(params)
      Result.new(outcome.is_a?(Task) ? finish(outcome) : JSON::Any.new(outcome), ui_uri_of(name))
    end

    # Returns the resources the server lists, as MCP::Resource objects whose
    # content is read when you first ask for it.
    def resources : Array(Resource)
      client.list("resources/list", "resources").compact_map(&.as_h?).map { |data| Resource.new(self, data) }
    end

    # Reads the resource at *uri* and returns an MCP::Resource. Given a
    # template from `#resource_templates`, *variables* fill it in.
    #
    #     files.resource("file:///project/README.md")
    #     files.resource("file:///{path}", path: "Gemfile")
    def resource(uri : String, **variables) : Resource
      uri = ResourceTemplate.expand(uri, Support::JSONValue.object(**variables)) unless variables.empty?
      contents = (request("resources/read", {"uri" => JSON::Any.new(uri)})["contents"]?.try(&.as_a?) || [] of JSON::Any)
        .compact_map(&.as_h?)
      data = contents.find { |content| content["uri"]?.try(&.as_s?) == uri } || contents.first?
      raise Error.new("#{name} returned no content for #{uri}") unless data

      Resource.new(self, data)
    end

    # Returns the server's resource templates as MCP::ResourceTemplate
    # objects.
    def resource_templates : Array(ResourceTemplate)
      client.list("resources/templates/list", "resourceTemplates").compact_map(&.as_h?)
        .map { |data| ResourceTemplate.new(self, data) }
    end

    # Returns the prompts the server offers, as MCP::Prompt objects.
    def prompts : Array(Prompt)
      client.list("prompts/list", "prompts").compact_map(&.as_h?).map { |data| Prompt.new(self, data) }
    end

    # Fills in the server prompt *name* with *arguments* and returns an
    # MCP::Prompt with its messages, ready for `Chat#ask`.
    #
    #     chat.ask github.prompt(:code_review, code: diff)
    def prompt(name : String | Symbol, **arguments) : Prompt
      filled = {} of String => JSON::Any
      arguments.each { |key, value| filled[key.to_s] = JSON::Any.new(value.to_s) }
      result = request("prompts/get", {"name" => JSON::Any.new(name.to_s), "arguments" => JSON::Any.new(filled)})
      list = result["messages"]?.try(&.as_a?) || [] of JSON::Any
      messages = list.compact_map(&.as_h?).map do |message|
        content, attachments = Content.read(message["content"]?.try { |block| JSON::Any.new([block]) })
        Message.new(role: Support::JSONValue.string?(message["role"]?).to_s, content: content, attachments: attachments)
      end
      data = {"name" => JSON::Any.new(name.to_s), "description" => result["description"]? || JSON::Any.new(nil)}
      Prompt.new(self, data, messages: messages)
    end

    # Returns the skills the server lists, as MCP::Skill objects ready for
    # `Chat#with_skills`, or an empty Array for a server without skills. Only
    # the listing is fetched: each skill's files are read when the model loads
    # them. A server may leave skills out of its listing; `#skill` finds those
    # by URI.
    #
    #     chat.with_mcp(handbook).with_skills(handbook.skills)
    #
    # Raises InvalidSkillError when an entry breaks the Skills extension or
    # the Agent Skills specification.
    def skills : Array(MCP::Skill)
      MCP::Skill.listed(self, client)
    end

    # Returns the MCP::Skill whose `SKILL.md` is at *uri*, as the server
    # serves it now, whether or not it lists it.
    #
    #     handbook.skill("skill://acme/billing/refunds/SKILL.md")
    #
    # Raises MCP::Error when the server serves no skill there or no skills at
    # all, and InvalidSkillError when the entry is invalid.
    def skill(uri : String) : MCP::Skill
      MCP::Skill.fetched(self, client, uri)
    end

    # Returns the kinds of events the server announces, as MCP::EventType
    # objects, or an empty Array for a server without events.
    def event_types : Array(EventType)
      @event_types ||= EventType.offered(client)
    end

    # Returns the MCP::EventType *name* with the *arguments* that say which
    # events you want, ready to poll or subscribe to.
    #
    #     linear.event_type("issue.created", team: "ENG").poll
    #
    # Raises MCP::Error when the server does not list the event type.
    def event_type(name : String | Symbol, **arguments) : EventType
      EventType.named(event_types, name, self.name).with(Support::JSONValue.object(**arguments))
    end

    # Asks the server to complete the first of *values* for *reference*, with
    # the rest as context.
    #
    # :nodoc:
    def suggest(reference : Hash(String, JSON::Any), values : Hash(String, String)) : Array(String)
      entries = values.to_a
      argument = entries.first? || raise ArgumentError.new("Pass the value to complete as a keyword")
      filled = entries[1..]
      params = {
        "ref"      => JSON::Any.new(reference),
        "argument" => JSON::Any.new({"name" => JSON::Any.new(argument[0]), "value" => JSON::Any.new(argument[1])}),
      }
      unless filled.empty?
        context = filled.to_h { |key, filler| {key, JSON::Any.new(filler)} }
        params["context"] = JSON::Any.new({"arguments" => JSON::Any.new(context)})
      end
      completion = Support::JSONValue.dig?(client.request("completion/complete", params), "completion", "values")
      (completion.try(&.as_a?) || [] of JSON::Any).map { |value| value.as_s? || value.to_s }
    end

    # Returns whether *tool*, one of this MCP's tools, needs approval
    # according to `requires_approval`.
    #
    # :nodoc:
    def requires_approval?(tool : MCP::Tool) : Bool
      settings.approvals.any? do |names, condition|
        next false unless names.empty? || names.includes?(tool.server_name)

        condition.nil? || condition.call(self, tool)
      end
    end

    # Returns whether *tool*, one of this MCP's tools, is deferred according
    # to `defer` or the tool's own `Tool#deferred?`.
    #
    # :nodoc:
    def defers?(tool : CrystalLLM::Tool) : Bool
      return true if tool.deferred?

      settings.deferrals.any? do |names|
        names.empty? || (tool.is_a?(MCP::Tool) && names.includes?(tool.server_name))
      end
    end

    # Runs *tool*, one of this MCP's tools, with the model's *arguments*.
    #
    # :nodoc:
    def run(tool : MCP::Tool, arguments : Hash(String, JSON::Any), *, input : Hash(String, JSON::Any)? = nil) : ToolResult
      params = {
        "name"      => JSON::Any.new(tool.server_name),
        "arguments" => JSON::Any.new(arguments.merge(tool.resolved_fixed_arguments)),
      }
      outcome = Outages.calling(self, tool, input) { call_tool(params, input: input) }
      case outcome
      when Task             then return outcome
      when Outages::Failure then return JSON::Any.new(outcome.to_h)
      end

      result = Result.new(outcome, tool.ui_uri)
      return result.ui_uri ? result : JSON::Any.new({"error" => JSON::Any.new(result.text)}) if result.error?

      wrap = tool.wrap
      wrap ? wrap.call(self, result, arguments) : result
    end

    # Checks on the task *id* once and returns its state, reporting what it
    # is doing as progress.
    #
    # :nodoc:
    def poll_task(id : String?) : Hash(String, JSON::Any)
      data = client.request("tasks/get", {"taskId" => JSON::Any.new(id)})
      message = Support::JSONValue.string?(data["statusMessage"]?)
      if message && %w[working input_required].includes?(Support::JSONValue.string?(data["status"]?))
        progress_listeners.each(&.call(Progress.new(message: message)))
      end
      data
    end

    # Asks the server to cancel the task *id*.
    #
    # :nodoc:
    def cancel_task(id : String?) : Hash(String, JSON::Any)
      client.request("tasks/cancel", {"taskId" => JSON::Any.new(id)})
    end

    # Checks on *task* until it is done, as `MCP::Task#wait` describes.
    #
    # :nodoc:
    def await_task(task : Task, *, timeout : Float64? = nil, interval : Float64? = nil) : Task
      limit = timeout || settings.timeout || config.request_timeout.to_f64
      deadline = Time.instant + limit.seconds
      until task.complete?
        ask_for_task_input(task) if task.status == "input_required"
        remaining = (deadline - Time.instant).total_seconds
        raise Error.new("Task #{task.id} did not finish in #{format_seconds(limit)} seconds") unless remaining > 0

        Support::Cancellation.pause({interval || poll_interval(task), remaining}.min)
        task.refresh
      end
      raise task.error unless task.succeeded?

      task
    end

    # Returns the instructions the server gives for using it, or nil.
    def instructions : String?
      Support::JSONValue.string?(client.server["instructions"]?)
    end

    # Returns the version the server reports for itself, or nil.
    def version : String?
      Support::JSONValue.string?(server_info["version"]?)
    end

    # Returns whether the owner has authorized this server. False when a
    # nonrenewable token expires or a refresh finds the grant revoked. Only
    # for servers declared with `oauth`.
    def authorized? : Bool
      oauth_client.authorized?
    end

    # Returns the URL to send the user to so they can authorize this server.
    # The authorization server redirects back to *redirect_uri*, whose
    # parameters go to `#authorize`.
    def authorization_url(*, redirect_uri : String) : String
      oauth_client.authorization_url(redirect_uri: redirect_uri, challenge: @challenge || challenge)
    end

    # Completes an authorization with the parameters of the callback request.
    # Returns `self`.
    #
    #     Linear.new(user: current_user).authorize(params)
    #
    # Raises MCP::Error when the callback does not match the authorization
    # that `#authorization_url` started.
    def authorize(params : Hash(String, String)) : self
      oauth_client.authorize(params)
      self
    end

    # :ditto:
    def authorize(params : URI::Params) : self
      given = {} of String => String
      params.each { |key, value| given[key] ||= value }
      authorize(given)
    end

    # :ditto:
    def authorize(params : Hash | NamedTuple) : self
      given = {} of String => String
      params.each { |key, value| given[key.to_s] = value.to_s unless value.nil? }
      authorize(given)
    end

    # :ditto:
    def authorize(**params) : self
      authorize(params)
    end

    # Forgets the owner's credentials for this server. Returns `self`.
    def deauthorize : self
      oauth_client.deauthorize
      self
    end

    # Listens for the server's changes in a fiber of its own until `#close`,
    # so `after_change` callbacks run as changes happen and `#tools` follows
    # the server's list. Pass *resources*, as URIs or MCP::Resource objects,
    # to hear when their content changes, and *tasks*, as MCP::Task objects
    # or their IDs, to hear when their status changes. Returns `self` once the
    # server confirms. An OAuth listener follows token refreshes, but never
    # reconnects under a new sign-in. Call `#listen` again to subscribe with
    # the new account.
    #
    #     handbook = Handbook.new.listen(resources: ["handbook://policies"])
    #     reports.listen(tasks: chat.pending_tasks)
    #
    # *concurrency* says where it listens: "fibers" (or `true`), the default,
    # in a fiber of its own. `false` listens in your fiber, and returns `self`
    # only when the server ends the subscription for good. Call `#close` in
    # the block to stop sooner. It waits for the server's confirmation as long
    # as the connection does.
    #
    #     reports.listen(tasks: [task], concurrency: false) { |change| reports.close if done?(change) }
    #
    # A block receives each change after the `after_change` callbacks ran, in
    # the listener's fiber or the caller's, and an exception it raises is
    # logged.
    #
    #     handbook.listen(resources: ["handbook://policies"]) do |change|
    #       cache.delete("handbook/policies") if change.is_a?(CrystalLLM::MCP::Resource)
    #     end
    #
    # One MCP has one listener: a later call replaces what an earlier one
    # listened to, its *concurrency* and its block, and a call without
    # *resources* or *tasks* for a server that announces no changes stops
    # listening. Raises CrystalLLM::ConnectionError when a server over HTTP
    # cannot be reached, and MCP::Error when the server does not send updates
    # for the resources or tasks or before a listen with `false` returns.
    #
    # Divergence: the block is captured, so Ruby's `break` out of it does not
    # compile; `#close` in it does the same.
    def listen(*, resources = [] of String, tasks = [] of String, concurrency : Bool | String | Symbol = "fibers",
               &block : Change ->) : self
      listen_for(resources, tasks, concurrency, block)
      self
    end

    # :ditto:
    def listen(*, resources = [] of String, tasks = [] of String, concurrency : Bool | String | Symbol = "fibers") : self
      listen_for(resources, tasks, concurrency, nil)
      self
    end

    private def listen_for(resources, tasks, concurrency : Bool | String | Symbol, heard : Proc(Change, Nil)?) : Nil
      mode = Listener.concurrency(concurrency)
      options = client.request_options
      changes = Listener.filter(client.server(options)["capabilities"]?, resources, tasks)
      mode ? listener.start(changes, options, heard: heard) : listener.listen(changes, options, heard: heard)
    end

    # Closes the connection, stopping a stdio server's process and ending the
    # session of a server that keeps one, and stops listening. The next
    # request reconnects. Close an MCP that listens with `concurrency: false`
    # from the block; elsewhere it raises MCP::Error.
    def close : Nil
      @listener.try(&.stop)
      @client.try(&.close)
    end

    # :nodoc:
    def rescue_handler_for(exception : Exception) : String?
      self.class.rescue_handler_for(exception)
    end

    # :nodoc:
    def config : Configuration
      @context.try(&.config) || CrystalLLM.config
    end

    # :nodoc:
    def forget_tools : Nil
      @tool_changes += 1
      @tools = nil
      @server_tools = nil
    end

    # Every server tool is also a method: `linear.list_issues(query: "bug")`
    # is `linear.call(:list_issues, query: "bug")`.
    macro method_missing(call)
      {% if call.args.empty? && !call.block %}
        unless server_tool?({{ call.name.stringify }})
          raise ArgumentError.new("#{name} has no tool named {{ call.name.id }}")
        end

        self.call({{ call.name.stringify }}, {% for argument in (call.named_args || [] of Nil) %} {{ argument.name.id }}: {{ argument.value }}, {% end %})
      {% else %}
        {% raise "undefined method '#{call.name}' for #{@type}: server tools take keyword arguments only" %}
      {% end %}
    end

    private def request(method : String, params : Hash(String, JSON::Any), *,
                        input : Hash(String, JSON::Any)? = nil) : Hash(String, JSON::Any)
      result = if input
                 saved = (input["requests"]?.try(&.as_a?) || [] of JSON::Any).compact_map(&.as_h?).map { |data| Question.from_h(data) }
                 send_answers(method, params, saved, input["request_state"]?)
               else
                 send_request(method, params)
               end
      INPUT_ROUNDS.times do
        return result unless Support::JSONValue.string?(result["resultType"]?) == "input_required"

        requests = requests_for_input(result)
        state = result["requestState"]? || JSON::Any.new(nil)
        unless requests.all?(&.answered?)
          raise MCP::InputRequiredError.new(name, requests, {"request_state" => state})
        end

        result = send_answers(method, params, requests, state)
      end
      raise Error.new("#{name} kept asking for input")
    end

    private def send_answers(method : String, params : Hash(String, JSON::Any), requests : Array(Question),
                             state : JSON::Any?) : Hash(String, JSON::Any)
      answered = params.merge({"inputResponses" => JSON::Any.new(responses(requests))})
      answered["requestState"] = state if state && !state.raw.nil?
      send_request(method, answered)
    end

    private def responses(requests : Array(Question)) : Hash(String, JSON::Any)
      requests.to_h do |question|
        {question.key, JSON::Any.new(question.response.try(&.reject("note")))}
      end
    end

    private def call_tool(params : Hash(String, JSON::Any), *,
                          input : Hash(String, JSON::Any)? = nil) : Hash(String, JSON::Any) | Task
      if input && input.has_key?("task")
        answered = input["requests"]?.try(&.as_a?).try(&.compact_map(&.as_h?).map { |data| Question.from_h(data) })
        return check_task(Task.load(self, input), answered)
      end

      data = request_tool(params, input: input)
      Support::JSONValue.string?(data["resultType"]?) == "task" ? Task.new(self, data) : data
    end

    private def request_tool(params : Hash(String, JSON::Any), *, input : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)
      request("tools/call", params, input: input)
    rescue error : Error
      forget_tools if UNKNOWN_TOOL_ERRORS.includes?(error.code)
      raise error
    end

    private def check_task(task : Task, answered_requests : Array(Question)?) : Hash(String, JSON::Any) | Task
      update_task(task, answered_requests) if answered_requests
      task.refresh
      return Support::JSONValue.hash?(task.data["result"]?) || {} of String => JSON::Any if task.succeeded?
      raise task.error if task.complete?

      ask_for_task_input(task) if task.status == "input_required"
      task
    end

    private def ask_for_task_input(task : Task) : Nil
      pending = Support::JSONValue.hash?(task.data["inputRequests"]?) || {} of String => JSON::Any
      requests = requests_for_input({"inputRequests" => JSON::Any.new(pending.reject(task.answered))})
      return if requests.empty?
      raise MCP::InputRequiredError.new(name, requests, task.to_h) unless requests.all?(&.answered?)

      update_task(task, requests)
    end

    private def update_task(task : Task, requests : Array(Question)) : Nil
      answers = responses(requests)
      client.request("tasks/update", {"taskId" => JSON::Any.new(task.id), "inputResponses" => JSON::Any.new(answers)})
      task.record_answers(answers.keys)
    end

    private def poll_interval(task : Task) : Float64
      interval = task.poll_interval
      interval && interval > 0 ? interval : POLL_INTERVAL
    end

    private def finish(task : Task) : JSON::Any?
      task.wait.data["result"]?
    rescue error : Exception
      begin
        task.cancel
      rescue cancel_error : CrystalLLM::Error | IO::Error
        CrystalLLM.logger.debug { "#{name} could not cancel task #{task.id}: #{cancel_error.message}" }
      end
      raise error
    end

    private def requests_for_input(result : Hash(String, JSON::Any)) : Array(Question)
      pending = Support::JSONValue.hash?(result["inputRequests"]?) || {} of String => JSON::Any
      pending.compact_map do |key, request|
        data = request.as_h? || next
        next unless Support::JSONValue.string?(data["method"]?) == "elicitation/create"

        question = Question.new(key, Support::JSONValue.hash?(data["params"]?) || {} of String => JSON::Any)
        if accepts?(question)
          settings.before_input_request.each do |callback|
            callback.call(self, question) unless question.answered?
          end
        else
          question.decline
        end
        question
      end
    end

    private def accepts?(question : Question) : Bool
      kinds = settings.accepted_input_requests
      return kinds.includes?("form") unless question.url?

      kinds.includes?("url") && HTTP.web?(question.url)
    end

    private def send_request(method : String, params : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      headers = method == "tools/call" ? mirrored_headers(params) : {} of String => String
      listeners = progress_listeners
      level = settings.log_level
      return client.request(method, params, headers: headers) if listeners.empty? && level.nil?

      token = listeners.empty? ? nil : UUID.random.to_s
      meta = {} of String => JSON::Any
      meta["progressToken"] = JSON::Any.new(token) if token
      meta["io.modelcontextprotocol/logLevel"] = JSON::Any.new(level) if level
      client.request(method, params.merge({"_meta" => JSON::Any.new(meta)}), headers: headers) do |notification|
        data = Support::JSONValue.hash?(notification["params"]?) || {} of String => JSON::Any
        case Support::JSONValue.string?(notification["method"]?)
        when "notifications/progress" then report_progress(data, token, listeners)
        when "notifications/message"  then log(data, level)
        end
        nil
      end
    end

    private def report_progress(data : Hash(String, JSON::Any), token : String?,
                                listeners : Array(Proc(Progress, Nil))) : Nil
      return unless token && data["progressToken"]?.try(&.as_s?) == token

      progress = Progress.new(value: number(data["progress"]?), total: number(data["total"]?),
        message: Support::JSONValue.string?(data["message"]?))
      listeners.each(&.call(progress))
    end

    private def number(value : JSON::Any?) : Int64 | Float64 | Nil
      case raw = value.try(&.raw)
      when Int64, Float64 then raw
      end
    end

    private def log(data : Hash(String, JSON::Any), minimum : String?) : Nil
      level = data["level"]?.try { |value| value.as_s? || value.to_s }.to_s
      return unless minimum && (index = LOG_LEVELS.index(level)) && index >= (LOG_LEVELS.index(minimum) || 0)

      logged = data["data"]?
      text = logged.try(&.as_s?) || (logged || JSON::Any.new(nil)).to_json
      source = Support::JSONValue.string?(data["logger"]?).try { |logger| " (#{logger})" }
      message = "#{name}#{source}: #{text}"
      logger = CrystalLLM.logger
      case level
      when "debug"                          then logger.debug { message }
      when "info", "notice"                 then logger.info { message }
      when "warning"                        then logger.warn { message }
      when "error"                          then logger.error { message }
      when "critical", "alert", "emergency" then logger.fatal { message }
      end
    end

    private def progress_listeners : Array(Proc(Progress, Nil))
      listeners = settings.after_progress.map do |callback|
        ->(progress : Progress) { callback.call(self, progress) }
      end
      Support::ProgressReporter.listener.try { |listener| listeners << listener }
      listeners
    end

    private def mirrored_headers(params : Hash(String, JSON::Any)) : Hash(String, String)
      definition = server_tool(Support::JSONValue.string?(params["name"]?).to_s)
      arguments = Support::JSONValue.hash?(params["arguments"]?) || {} of String => JSON::Any
      definition ? ParamHeaders.for(definition, arguments) : {} of String => String
    end

    private def ui_uri_of(name : String | Symbol) : String?
      definition = server_tool(name.to_s)
      Apps.uri(Support::JSONValue.hash?(definition["_meta"]?) || {} of String => JSON::Any) if definition
    end

    private def shape(definition : Hash(String, JSON::Any)) : MCP::Tool?
      name = Support::JSONValue.string?(definition["name"]?).to_s
      only = settings.only
      return if (only && !only.includes?(name)) || settings.except.includes?(name)

      options = settings.named_tools.select { |declared, _| declared == name }
        .reduce(ToolOptions.new) { |merged, (_, declared)| merged.merge(declared) }
      MCP::Tool.new(self, definition, prefix: settings.prefix, as: options.rename, description: options.description,
        fixed_arguments: options.fixed_arguments, wrap: options.wrap)
    end

    private def added_tools : Array(CrystalLLM::Tool)
      settings.added_tools.map(&.call(self))
    end

    private def check_declared_tools(definitions : Array(Hash(String, JSON::Any))) : Nil
      declared = (settings.only || [] of String) + settings.approvals.flat_map(&.[0]) + settings.named_tools.map(&.[0])
      offered = definitions.compact_map { |definition| Support::JSONValue.string?(definition["name"]?) }
      missing = declared.uniq - offered
      return if missing.empty?

      raise ConfigurationError.new("#{name} declares #{missing.join(", ")}, which the server does not offer")
    end

    private def server_tool?(name : String) : Bool
      !server_tool(name).nil?
    end

    private def server_tool(name : String) : Hash(String, JSON::Any)?
      server_tools.find { |definition| definition["name"]?.try(&.as_s?) == name }
    end

    private def server_tools : Array(Hash(String, JSON::Any))
      @server_tools.try { |tools| return tools }

      changes = @tool_changes
      tools = client.list("tools/list", "tools").compact_map(&.as_h?).select { |definition| ParamHeaders.valid?(definition) }
      @server_tools = tools if changes == @tool_changes
      tools
    end

    private def changed(notification : Hash(String, JSON::Any), heard : Proc(Change, Nil)? = nil) : Nil
      case Support::JSONValue.string?(notification["method"]?)
      when Client::ACKNOWLEDGED
        forget_tools
      when "notifications/tools/list_changed"
        forget_tools
        announce("tools", heard)
      when "notifications/prompts/list_changed"   then announce("prompts", heard)
      when "notifications/resources/list_changed" then announce("resources", heard)
      when "notifications/resources/updated"
        uri = Support::JSONValue.dig?(notification, "params", "uri") || JSON::Any.new(nil)
        announce(Resource.new(self, {"uri" => uri}), heard)
      when "notifications/tasks"
        params = Support::JSONValue.hash?(notification["params"]?) || {} of String => JSON::Any
        announce(Task.new(self, params.reject("_meta")), heard)
      end
    end

    private def announce(change : Change, heard : Proc(Change, Nil)?) : Nil
      settings.after_change.each(&.call(self, change))
    ensure
      heard.try(&.call(change))
    end

    private def listener : Listener
      @listener ||= Listener.new(client, name: name, timeout: settings.timeout || config.request_timeout.to_f64,
        resumed: ->(listened : Hash(String, JSON::Any)) { caught_up(listened, heard) }) do |notification|
        changed(notification, heard)
      end
    end

    private def heard : Proc(Change, Nil)?
      @listener.try(&.heard)
    end

    private def caught_up(listened : Hash(String, JSON::Any), heard : Proc(Change, Nil)?) : Nil
      %w[tools prompts resources].each do |list|
        announce(list, heard) if Support::JSONValue.truthy?(listened["#{list}ListChanged"]?)
      end
      Support::JSONValue.strings(listened["resourceSubscriptions"]?).each do |uri|
        announce(Resource.new(self, {"uri" => JSON::Any.new(uri)}), heard)
      end
      Support::JSONValue.strings(listened["taskIds"]?).each { |id| announce(Task.new(self, poll_task(id)), heard) }
    end

    private def server_info : Hash(String, JSON::Any)
      server = client.server
      Support::JSONValue.hash?(server["serverInfo"]?) ||
        Support::JSONValue.hash?(Support::JSONValue.dig?(server, "_meta", "io.modelcontextprotocol/serverInfo")) ||
        {} of String => JSON::Any
    end

    private def client : Client
      @client ||= Client.new(build_transport, capabilities: capabilities) { |notification| changed(notification) }
    end

    private def capabilities : Hash(String, JSON::Any)
      kinds = settings.accepted_input_requests
      extensions = OAuth.extensions(settings.oauth).merge(settings.extensions.transform_values { |value| JSON::Any.new(value) })
      capabilities = {} of String => JSON::Any
      unless kinds.empty?
        capabilities["elicitation"] = JSON::Any.new(kinds.to_h { |kind| {kind, JSON::Any.new({} of String => JSON::Any)} })
      end
      capabilities["extensions"] = JSON::Any.new(extensions) unless extensions.empty?
      capabilities
    end

    private def build_transport : Transport
      if setting = settings.transport
        setting.resolve(self)
      elsif settings.url
        http_transport
      elsif command = settings.command
        parts = command.map(&.resolve(self))
        Stdio.new(parts, env: -> { settings.env.transform_values(&.resolve(self)) },
          directory: settings.directory.try(&.resolve(self)), timeout: settings.timeout, config: config)
      else
        raise ConfigurationError.new("#{settings.class_name || "MCP"} needs a url, a command, or a transport")
      end
    end

    private def http_transport(*, discovery : Bool = false) : HTTP
      headers = if discovery
                  HTTP.discovery_headers(settings.headers, &.resolve(self))
                else
                  ->(_verb : String) { request_headers }
                end
      oauth = oauth_client if settings.oauth && !discovery
      HTTP.new(settings.url.try(&.resolve(self)).to_s, allow_http: settings.allow_http?, headers: headers,
        timeout: settings.timeout, oauth: oauth,
        on_challenge: ->(challenge : OAuth::Challenge) { @challenge = challenge; nil },
        idempotent: ->(tool_name : String?) { idempotent?(tool_name) }, config: config)
    end

    private def idempotent?(name : String?) : Bool
      definition = @server_tools.try(&.find { |server_tool| server_tool["name"]?.try(&.as_s?) == name })
      !definition.nil? && MCP::Tool.new(self, definition).idempotent?
    end

    private def request_headers : Hash(String, String)
      headers = settings.headers.transform_values(&.resolve(self))
      return headers if settings.oauth

      token = settings.bearer_token.try(&.resolve(self))
      token ? headers.merge({"Authorization" => "Bearer #{token}"}) : headers
    end

    protected def oauth_client : OAuth
      options = settings.oauth || raise ConfigurationError.new("#{name} does not use OAuth")
      owner = options.owner.try(&.resolve(self))
      raise ArgumentError.new("#{name} needs an owner for OAuth credentials") if options.owner && owner.nil?

      @oauth ||= OAuth.new(settings.url.try(&.resolve(self)).to_s, owner: owner, scopes: options.scopes,
        client_id: options.client_id.try(&.resolve(self)), client_secret: options.client_secret.try(&.resolve(self)),
        grant: options.grant, private_key: options.private_key.try(&.resolve(self)),
        assertion: options.assertion.try { |assertion| -> { assertion.resolve(self) } },
        identity_provider: options.identity_provider.try { |provider| -> { provider.transform_values(&.resolve(self)) } },
        authorization_params: options.authorization_params.try { |params| -> { params.transform_values(&.resolve(self)) } },
        config: config)
    end

    private def challenge : OAuth::Challenge?
      # An expired grant stops requests locally. A new discovery without
      # credentials can still recover the server's custom metadata URL.
      probe = Client.new(http_transport(discovery: true)) if settings.transport.nil? && oauth_client.expired?
      (probe || client).server
      nil
    rescue UnauthorizedError
      @challenge
    ensure
      probe.try(&.close)
    end

    private def format_seconds(seconds : Float64) : String
      seconds == seconds.to_i ? seconds.to_i.to_s : seconds.to_s
    end

    private def inspect_attributes
      {name: name, url: settings.literal_url, command: settings.command.try { settings.literal_command.compact.join(' ') }}
    end

    # The MCP `CrystalLLM.mcp` and `MCP.define` build: its settings are its
    # own, where a subclass's belong to its class.
    #
    # :nodoc:
    class Inline < MCP
      @inline_settings : Settings? = nil

      # :nodoc:
      setter inline_settings : Settings?

      def settings : Settings
        @inline_settings || self.class.settings
      end
    end
  end
end
