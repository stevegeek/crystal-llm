# ported from lib/ruby_llm/question.rb @ ruby_llm 2.3.0
require "json"
require "random/secure"

module CrystalLLM
  # A question a tool call waits on until a person answers it: the approval a
  # tool declared with `Tool.requires_approval` asks before it runs, a
  # question the tool asks itself with `Tool#ask`, or one an MCP server asks
  # while it works on the call. `Chat#pending_questions` returns the questions
  # a chat waits on.
  #
  #     question = chat.pending_questions.first
  #     question.message              # => "Window or aisle?"
  #     question.fields.first.choices # => ["window", "aisle"]
  #     question.answer "window"
  #     chat.complete
  #
  # An approval asks whether its call may run, so it is answered yes or no:
  #
  #     question.approval?      # => true
  #     question.tool_call.name # => "issue_refund"
  #     question.approve        # or question.decline("Not on this account")
  #
  # A server can also ask the person to visit a page, such as to connect an
  # account: `url?` is true, and answering says they agreed to go. Before a
  # server's question reaches the chat, `MCP.before_input_request` callbacks
  # can answer it.
  #
  # Divergences from ruby_llm: field names are Strings, and the values of an
  # answer, a field's choices, and its default are `JSON::Any`, which compare
  # equal to the plain values they hold. The `ActionController::Parameters` a
  # Rails form sends have no counterpart; a Hash is taken as it is.
  class Question
    include Support::Inspectable

    # The chat a question came from, which records its answer. `answer`,
    # `decline`, and `approve` hand over to it, as `Chat#answer`,
    # `Chat#decline`, and `Chat#approve` do when given the question.
    module Conversation
      abstract def answer(question : Question, value : JSON::Any?, values : Hash(String, JSON::Any))
      abstract def decline(question : Question, note : JSON::Any?)
      abstract def approve(question : Question, *, remember : Bool, arguments : Hash(String, JSON::Any)?)
    end

    # :nodoc:
    ACCEPTED = {"action" => JSON::Any.new("accept")}
    # :nodoc:
    APPROVAL = "approval"
    # :nodoc:
    DECLINED = {"action" => JSON::Any.new("decline")}

    private BOOLEANS = {
      "true" => true, "1" => true, "yes" => true, "on" => true,
      "false" => false, "0" => false, "no" => false, "off" => false,
    }
    private TYPES = {
      "string" => "text", "integer" => "a whole number", "number" => "a number",
      "boolean" => "true or false", "array" => "a list",
    }

    # A value a question asks for. `choices` lists the values a field offers,
    # and `choice_titles` maps each one to the title to show for it, which is
    # the value itself when the field gives it none:
    #
    #     field.choices       # => ["s", "l"]
    #     field.choice_titles # => {"s" => "Small", "l" => "Large"}
    #
    # Both are nil for a field that takes any value.
    record Field,
      name : String,
      type : String? = nil,
      title : String? = nil,
      description : String? = nil,
      required : Bool = false,
      choices : Array(JSON::Any)? = nil,
      default : JSON::Any? = nil,
      choice_titles : Hash(JSON::Any, JSON::Any)? = nil do
      # Returns whether the question needs this value.
      def required? : Bool
        required
      end
    end

    # The question, or nil for an approval.
    getter message : String?

    # The page the question asks the person to visit, or nil. When an MCP
    # server asks, show the whole address before the person goes, since the
    # server chose it. CrystalLLM declines a server's request to visit
    # anything but an `http` or `https` address (see `MCP.input_requests`).
    getter url : String?

    # The values the question asks for, as Field objects: one for a question
    # `Tool#ask` asks without a block, none for an approval or a page to
    # visit.
    getter fields : Array(Field)

    # The ToolCall that waits on the question, when it came from a chat.
    getter tool_call : ToolCall?

    # :nodoc:
    getter key : String
    # :nodoc:
    getter response : Hash(String, JSON::Any)?

    # Returns the question `Tool#ask` asks as its *index*th: one that takes
    # free text or one of *choices*, a visit to *url*, or the fields *schema*
    # describes.
    #
    # :nodoc:
    def self.asked(index : Int, message, *, choices = nil, url = nil, schema : Hash(String, JSON::Any)? = nil) : Question
      params = {"mode" => JSON::Any.new(url ? "url" : "form"), "message" => JSON::Any.new(message.to_s)}
      if url
        params["url"] = JSON::Any.new(url.to_s)
      else
        params["requestedSchema"] = JSON::Any.new(schema || answer_schema(choices))
      end
      new("ask_#{index}", JSON.parse(params.to_json).as_h)
    end

    # Returns the approval *chat* waits on before it runs *tool_call*.
    #
    # :nodoc:
    def self.approval(tool_call : ToolCall, *, chat : Conversation?) : Question
      new("approval", {} of String => JSON::Any, id: tool_call.id.to_s, tool_call: tool_call, chat: chat,
        approval: true)
    end

    # :nodoc:
    def self.from_h(data : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil,
                    chat : Conversation? = nil) : Question
      key = data["key"].as_s
      params = data["params"]?.try(&.as_h?) || {} of String => JSON::Any
      nested = nested_call(data["call"]?.try(&.as_h?))
      new(key, params, id: data["id"]?.try(&.as_s?) || key, response: data["response"]?.try(&.as_h?),
        tool_call: nested || tool_call, chat: chat, approval: params["mode"]?.try(&.as_s?) == APPROVAL,
        asked_by: nested ? tool_call : nil)
    end

    private def self.nested_call(data : Nil) : ToolCall?
      nil
    end

    private def self.nested_call(data : Hash(String, JSON::Any)) : ToolCall?
      ToolCall.new(id: Support::JSONValue.string?(data["id"]?), name: Support::JSONValue.string?(data["name"]?),
        namespace: Support::JSONValue.string?(data["namespace"]?), arguments: data["arguments"]?)
    end

    # Returns the response that declines a question, keeping *note* for the
    # model unless it is blank.
    #
    # :nodoc:
    def self.declined(note) : Hash(String, JSON::Any)
      value = Support::JSONValue.any(note)
      if hash = value.as_h?
        return hash.empty? ? DECLINED : DECLINED.merge({"note" => value})
      end

      text = (value.as_s? || value.raw.to_s).strip
      text.empty? ? DECLINED : DECLINED.merge({"note" => JSON::Any.new(text)})
    end

    # Returns the call *decision* approves: the ToolCall of an approval, or
    # *decision* itself, such as a ToolCall or its id. Raises ArgumentError
    # for any other Question, which takes *instead*.
    #
    # :nodoc:
    def self.decided_call(decision : Question, instead : String) : ToolCall?
      unless decision.approval?
        raise ArgumentError.new("This question is not an approval: #{instead} it instead.")
      end

      decision.tool_call
    end

    # :ditto:
    def self.decided_call(decision : ToolCall | String, instead : String) : ToolCall | String
      decision
    end

    private def self.answer_schema(choices) : Hash(String, JSON::Any)
      answer = {"type" => JSON::Any.new("string")}.merge(choice_schema(choices))
      {
        "type"       => JSON::Any.new("object"),
        "properties" => JSON::Any.new({"answer" => JSON::Any.new(answer)}),
        "required"   => JSON::Any.new([JSON::Any.new("answer")]),
      }
    end

    private def self.choice_schema(choices : Nil) : Hash(String, JSON::Any)
      {} of String => JSON::Any
    end

    private def self.choice_schema(choices : Hash) : Hash(String, JSON::Any)
      raise ArgumentError.new("choices: needs at least one choice.") if choices.empty?

      values = choices.keys.map(&.to_s)
      if repeated = values.find { |value| values.count(value) > 1 }
        raise ArgumentError.new("choices: has more than one choice #{repeated.inspect}.")
      end

      options = choices.map do |value, title|
        JSON::Any.new({"const" => JSON::Any.new(value.to_s), "title" => JSON::Any.new((title || value).to_s)})
      end
      {"oneOf" => JSON::Any.new(options)}
    end

    private def self.choice_schema(choices : Enumerable) : Hash(String, JSON::Any)
      values = choices.map { |choice| JSON::Any.new(choice.to_s) }.to_a
      raise ArgumentError.new("choices: needs at least one choice.") if values.empty?

      {"enum" => JSON::Any.new(values)}
    end

    @params : Hash(String, JSON::Any)
    @nonce : String
    @chat : Conversation?
    @approval : Bool
    @asked_by : ToolCall?

    # :nodoc:
    def initialize(@key : String, @params : Hash(String, JSON::Any), *, id : String = Random::Secure.hex(8),
                   @response : Hash(String, JSON::Any)? = nil, @tool_call : ToolCall? = nil,
                   @chat : Conversation? = nil, @approval : Bool = false, @asked_by : ToolCall? = nil)
      @nonce = id
      @message = @params["message"]?.try(&.as_s?)
      # A url that is not a String is still a page to visit, as in ruby_llm,
      # so it is declined as no web page's address rather than taken as a form.
      @url = @params["mode"]?.try(&.as_s?) == "url" ? @params["url"]?.try { |url| url.as_s? || (url.to_json unless url.raw.nil?) } : nil
      @fields = fields_from(@params["requestedSchema"]?.try(&.as_h?) || {} of String => JSON::Any)
    end

    # Returns a String that identifies the question among those of its chat.
    # `Chat#answer` and the other methods that take a question take its id
    # too, so a form can send it. An approval has its tool call's id.
    def id : String
      recorded = recorded_call
      return @nonce if recorded.nil? || (approval? && !nested?)

      "#{recorded.id}/#{@nonce}"
    end

    # Returns whether the question asks whether its call may run: the
    # approval of a tool declared with `Tool.requires_approval`. Answer it
    # with `approve` or `decline`.
    def approval? : Bool
      @approval
    end

    # Returns whether the question asks the person to visit `url`.
    def url? : Bool
      !@url.nil?
    end

    # Returns whether the question asks for `fields`.
    def form? : Bool
      !url? && !approval?
    end

    # Returns whether the question has been answered or declined.
    def answered? : Bool
      !@response.nil?
    end

    # Answers the question and returns `self`. A question with one field, as
    # `Tool#ask` asks without a block, takes its value. One with several
    # takes them by name, as keywords or a Hash, and a field left out takes
    # the default the question gives it. An approval or a page to visit takes
    # no value: answering an approval approves its call, and answering a page
    # says the person agreed to visit it.
    #
    #     question.answer "window"
    #     question.answer environment: "staging", reason: "Release 2.2"
    #
    # A question from a chat records the answer there, as `Chat#answer` does,
    # and the next `Chat#complete` carries the call on.
    #
    # Strings become the integers, numbers, and booleans the fields ask for,
    # the way a form sends them, a Symbol becomes text, text and the items of
    # a list lose the spaces around them, and a blank String counts as left
    # out. Raises ArgumentError, with a sentence to show the person, for a
    # value the question does not ask for, a choice it does not offer, a
    # value of the wrong type, or a required value left out.
    def answer(value = nil, **values) : self
      given = value.nil? ? nil : Support::JSONValue.any(value)
      named = Support::JSONValue.object(**values)
      if chat = @chat
        chat.answer(self, given, named)
      else
        respond(response_to(given, named))
      end
      self
    end

    # Declines the question and returns `self`. Declining an approval keeps
    # its call from running. A *note* tells the model why: an approval's call
    # gets it as its result, in place of a plain refusal, and a tool that
    # asked gets nil from `Tool#ask`, and the model gets the note after the
    # tool's result. A Hash *note* is an approval's whole result, as given,
    # and follows a tool's result as JSON. A question from a chat records it
    # there, as `Chat#decline` does.
    #
    #     question.decline
    #     question.decline("The order shipped already")
    #     question.decline({error: "Denied", reason: "Wrong account"})
    def decline(note = nil) : self
      if chat = @chat
        chat.decline(self, note.nil? ? nil : Support::JSONValue.any(note))
      else
        respond(Question.declined(note))
      end
      self
    end

    # Approves the call an approval asks about, as `Chat#approve` does, and
    # returns `self`. With `remember: true`, later calls to the same tool run
    # without asking for the rest of the chat. With *arguments*, the tool
    # runs with them in place of the model's.
    #
    #     question.approve(arguments: question.tool_call.not_nil!.arguments.merge({"amount" => JSON::Any.new(50)}))
    #
    # Raises ArgumentError for a question that is not an approval, and for
    # *arguments* on a question no chat asked.
    def approve(*, remember : Bool = false, arguments = nil) : self
      Question.decided_call(self, "answer")
      chat = @chat
      raise ArgumentError.new("Only a chat can run a call with other arguments") unless chat || arguments.nil?

      if chat
        chat.approve(self, remember: remember, arguments: Chat::ToolCallState.arguments_hash(arguments))
      else
        respond(ACCEPTED)
      end
      self
    end

    # Returns the response an answer of *value* and *values* makes, as
    # `answer` describes, raising ArgumentError for one it can't take.
    #
    # :nodoc:
    def response_to(value : JSON::Any?, values : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      return response_without(value, values) unless form?

      given = given_values(value, values)
      unknown = given.keys - @fields.map(&.name)
      raise ArgumentError.new("The question does not ask for #{listed(unknown, "or")}.") unless unknown.empty?

      ACCEPTED.merge({"content" => JSON::Any.new(content_from(given))})
    end

    # Returns what `Tool#ask` returns for the question's answer: nil when it
    # was declined, true for a page to visit, the values by name when
    # *by_name* (a block declared the fields), or else the one value.
    #
    # :nodoc:
    def asked_answer(by_name : Bool) : Bool | Hash(String, JSON::Any) | JSON::Any | Nil
      response = @response
      return nil unless response && response["action"]?.try(&.as_s?) == "accept"
      return true if url?

      content = response["content"]?.try(&.as_h?) || {} of String => JSON::Any
      by_name ? content : content["answer"]?
    end

    # Returns what approving a program's call records. No row of its own
    # remembers the call, so each is approved one at a time.
    #
    # :nodoc:
    def approval_response(*, remember : Bool, arguments : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)
      call = @tool_call
      raise ArgumentError.new("This approval has no tool call.") unless call
      if remember
        raise ArgumentError.new("#{call.name} was called from code, where calls are approved one at a time " \
                                "and cannot be remembered")
      end
      return ACCEPTED if arguments.nil?

      ACCEPTED.merge({"arguments" => JSON::Any.new(Chat::ToolCallState.approved_arguments(call, arguments))})
    end

    # Returns whether *question* asks what this one asks, so that an answer
    # to one answers the other: the same message and the same kind of answer,
    # with the same choices or fields, however the keys that describe them
    # are ordered or stored. A page to visit is the same page under another
    # address, since a sign-in link often changes on every run.
    #
    # :nodoc:
    def asks?(question : Question) : Bool
      comparable == question.comparable
    end

    # Records *response* as the question's own, and returns `self`.
    #
    # :nodoc:
    def respond(response : Hash(String, JSON::Any)) : self
      @response = response
      self
    end

    # Returns the call of the chat whose record keeps the answer:
    # `tool_call`, or the `run_code` call whose program made it.
    #
    # :nodoc:
    def recorded_call : ToolCall?
      @asked_by || @tool_call
    end

    # Returns whether a program made `tool_call`, so no message holds it.
    #
    # :nodoc:
    def nested? : Bool
      !@asked_by.nil?
    end

    # :nodoc:
    def nested_approval? : Bool
      nested? && approval?
    end

    # :nodoc:
    def tool_call_approval? : Bool
      approval? && !nested?
    end

    # Returns *input*, the state the question's call paused on, with
    # *response* as its answer while it still waits for one.
    #
    # :nodoc:
    def answered_input(input : Hash(String, JSON::Any), response : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      requests = (input["requests"]?.try(&.as_a?) || [] of JSON::Any).map do |entry|
        data = entry.as_h
        waiting = data["response"]?.try(&.raw).nil? && Question.from_h(data, tool_call: recorded_call).id == id
        waiting ? JSON::Any.new(data.merge({"response" => JSON::Any.new(response)})) : entry
      end
      input.merge({"requests" => JSON::Any.new(requests)})
    end

    # :nodoc:
    def to_h : Hash(String, JSON::Any)
      hash = {"id" => JSON::Any.new(@nonce), "key" => JSON::Any.new(@key), "params" => JSON::Any.new(@params)}
      if response = @response
        hash["response"] = JSON::Any.new(response)
      end
      if nested? && (call = @tool_call)
        hash["call"] = JSON::Any.new(call.to_h.select("id", "name", "namespace", "arguments"))
      end
      hash
    end

    # The question's params as JSON stores them, without a page's address.
    protected def comparable : Hash(String, JSON::Any)
      params = JSON.parse(@params.to_json).as_h
      params.delete("url") if params["mode"]?.try(&.as_s?) == "url"
      params
    end

    private def response_without(value : JSON::Any?, values : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      return ACCEPTED if blank?(value) && values.empty?

      raise ArgumentError.new("#{approval? ? "An approval" : "A page to visit"} takes no answer.")
    end

    private def given_values(value : JSON::Any?, values : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      given =
        if value.nil? || value.raw.nil?
          {} of String => JSON::Any
        elsif hash = value.as_h?
          hash
        else
          unless @fields.size == 1
            raise ArgumentError.new("The question asks for #{listed(@fields.map(&.name), "and")}: give each by name.")
          end

          {@fields.first.name => value}
        end
      given.merge(values)
    end

    private def content_from(given : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      content = {} of String => JSON::Any
      @fields.each do |field|
        answer = value_for(field, given[field.name]?)
        answer = field.default if answer.nil?
        raise ArgumentError.new("#{label(field)} needs an answer.") if answer.nil? && field.required?

        content[field.name] = answer unless answer.nil?
      end
      content
    end

    private def value_for(field : Field, value : JSON::Any?) : JSON::Any?
      return nil if value.nil?

      value = trimmed(value)
      return nil if blank?(value)

      typed(field, value).tap { |answer| offered(field, answer) }
    end

    private def typed(field : Field, value : JSON::Any) : JSON::Any
      if text = value.as_s?
        value = parsed(field, text)
      end
      if items = value.as_a?
        value = typed_items(field, items)
      end
      return value if of_type?(field, value)

      raise ArgumentError.new("#{label(field)} takes #{TYPES[field.type.to_s]}.")
    end

    private def of_type?(field : Field, value : JSON::Any) : Bool
      raw = value.raw
      case field.type
      when "string"  then raw.is_a?(String)
      when "integer" then raw.is_a?(Int64)
      when "number"  then raw.is_a?(Int64) || (raw.is_a?(Float64) && raw.finite?)
      when "boolean" then raw.is_a?(Bool)
      when "array"   then raw.is_a?(Array)
      else                true
      end
    end

    private def typed_items(field : Field, values : Array(JSON::Any)) : JSON::Any
      type = @params.dig?("requestedSchema", "properties", field.name, "items", "type").try(&.as_s?)
      return JSON::Any.new(values) if type == "array"

      item = field.copy_with(type: type)
      JSON::Any.new(values.map { |value| typed(item, value) })
    end

    private def parsed(field : Field, text : String) : JSON::Any
      case field.type
      when "integer"
        text.to_i64?(underscore: true).try { |integer| JSON::Any.new(integer) } || JSON::Any.new(text)
      when "number"
        text.to_f64?.try { |number| JSON::Any.new(number) } || JSON::Any.new(text)
      when "boolean"
        boolean = BOOLEANS[text.downcase]?
        boolean.nil? ? JSON::Any.new(text) : JSON::Any.new(boolean)
      when "array"
        JSON::Any.new([JSON::Any.new(text)])
      else
        JSON::Any.new(text)
      end
    end

    private def offered(field : Field, value : JSON::Any) : Nil
      choices = field.choices
      return unless choices

      (value.as_a? || [value]).each do |choice|
        next if choices.includes?(choice)

        raise ArgumentError.new("#{choice.raw.inspect} is not one of the choices: #{listed(choices, "or")}.")
      end
    end

    private def trimmed(value : JSON::Any) : JSON::Any
      if text = value.as_s?
        JSON::Any.new(text.strip)
      elsif items = value.as_a?
        JSON::Any.new(items.map { |item| trimmed(item) }.reject { |item| blank?(item) })
      else
        value
      end
    end

    private def blank?(value : JSON::Any?) : Bool
      case raw = value.try(&.raw)
      when Nil    then true
      when String then raw.strip.empty?
      when Array  then raw.empty?
      when Hash   then raw.empty?
      else             false
      end
    end

    private def label(field : Field) : String
      field.title || (@fields.size == 1 ? "The question" : humanized(field.name))
    end

    private def humanized(name : String) : String
      spaced = name.gsub(/([a-z\d])([A-Z])|([A-Z])([A-Z][a-z])/) do |_, match|
        "#{match[1]?}#{match[3]?} #{match[2]?}#{match[4]?}"
      end
      text = spaced.split(/[\s_-]+/).join(" ") { |word| word == word.upcase ? word : word.downcase }
      text.sub(/\A./, &.upcase)
    end

    private def listed(words : Array, conjunction : String) : String
      return words.join(" #{conjunction} ") if words.size < 3

      "#{words[0..-2].join(", ")}, #{conjunction} #{words.last}"
    end

    private def fields_from(schema : Hash(String, JSON::Any)) : Array(Field)
      required = Support::JSONValue.strings(schema["required"]?)
      properties = schema["properties"]?.try(&.as_h?) || {} of String => JSON::Any
      properties.map do |name, value|
        property = value.as_h? || {} of String => JSON::Any
        titled = titled_choices(property)
        Field.new(name: name, type: property["type"]?.try(&.as_s?), title: property["title"]?.try(&.as_s?),
          description: property["description"]?.try(&.as_s?), required: required.includes?(name),
          choices: titled.try(&.map(&.first)), default: Support::JSONValue.presence(property["default"]?),
          choice_titles: titled.try(&.to_h))
      end
    end

    private def titled_choices(property : Hash(String, JSON::Any)) : Array({JSON::Any, JSON::Any})?
      items = property["items"]?.try(&.as_h?) || {} of String => JSON::Any
      listed = property["enum"]? ? property : items
      titled =
        if values = listed["enum"]?.try(&.as_a?)
          names = listed["enumNames"]?.try(&.as_a?) || [] of JSON::Any
          values.map_with_index { |value, index| {value, names[index]? || value} }
        else
          options = property["oneOf"]?.try(&.as_a?) || items["anyOf"]?.try(&.as_a?) || [] of JSON::Any
          options.compact_map do |option|
            const = option["const"]?
            {const, Support::JSONValue.presence(option["title"]?) || const} if const
          end
        end
      titled unless titled.empty?
    end

    private def inspect_attributes
      {id: id, message: message, url: url, approval: (true if approval?),
       tool_call: (tool_call.try(&.name) if approval?), fields: fields.map(&.name)}
    end
  end
end
