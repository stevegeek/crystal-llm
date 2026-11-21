# ported from lib/ruby_llm/fallback.rb @ ruby_llm 2.2.3
module CrystalLLM
  # A Fallback is a fallback model target configured with
  # `Chat#with_fallbacks`. When the active model fails with a matching
  # error, the chat retries the request with each fallback in order.
  # Instances are yielded to `Chat#before_fallback` and
  # `Chat#after_fallback` callbacks, enriched with the details of that
  # attempt. With `drop_unsupported: true`, a retry of the same model
  # without a parameter it rejected is an attempt too: its `#from` and
  # `#to` are that model, and `#dropped_parameter` names what it left out.
  #
  #     chat = CrystalLLM.chat(model: "gpt-4.1")
  #       .with_fallbacks("gpt-4.1-mini", "claude-haiku-4-5")
  #
  #     chat.before_fallback do |fallback|
  #       puts "Falling back from #{fallback.from.try(&.id)} to #{fallback.to.try(&.id)}"
  #     end
  #
  #     chat.after_fallback do |fallback|
  #       puts "Fallback #{fallback.succeeded? ? "succeeded" : "failed"}"
  #     end
  class Fallback
    include Support::Inspectable

    # The error classes that trigger a fallback when `Chat#with_fallbacks`
    # is called without `on:`.
    DEFAULT_ERRORS = [
      RateLimitError,
      ServerError,
      ServiceUnavailableError,
      OverloadedError,
      ConnectionError,
    ] of Exception.class

    # The model id of the fallback target, or of the model a retry without a
    # rejected parameter runs on.
    getter id : String?

    # The provider slug of the fallback target as a String, or nil.
    getter provider : String?

    # The Model object the fallback was configured with, or nil when it was
    # configured with a model id.
    getter model : Model?

    # The Chat performing the fallback attempt.
    getter chat : Chat?

    # The error that triggered the fallback.
    getter error : Exception?

    # The Model the chat is falling back from.
    getter from : Model?

    # The Model the chat is falling back to.
    getter to : Model?

    # The fallback attempt number, starting at 1.
    getter attempt : Int32?

    # The parameter a retry on the same model left out, as
    # `UnsupportedParameterError#parameter` names it, or nil for a fallback
    # to another model. See `Chat#with_fallbacks`.
    getter dropped_parameter : String?

    # The response Message from a successful fallback attempt, or nil.
    getter response : Message?

    # The error raised by the fallback attempt itself, or nil if it
    # succeeded.
    getter fallback_error : Exception?

    # :nodoc:
    getter streaming : Bool

    # :nodoc:
    def self.build(value : Fallback) : Fallback
      value
    end

    # :nodoc:
    def self.build(value : Model) : Fallback
      new(model: value)
    end

    # :nodoc:
    def self.build(value : String | Symbol) : Fallback
      new(id: value.to_s)
    end

    # :nodoc:
    def self.build(value) : Fallback
      raise ArgumentError.new("Expected a model id or CrystalLLM::Model")
    end

    # Returns whether *error* is one of *errors* and may move on to a
    # fallback. A cancellation never does.
    #
    # :nodoc:
    def self.error?(error : Exception, errors : Enumerable(Exception.class)) : Bool
      !error.is_a?(CancelledError) && errors.any? { |error_class| error_class === error }
    end

    # Takes fallbacks off *queue* until the block accepts one, skipping
    # those whose model can't be resolved. Returns the fallback and the
    # block's value, or nil when none is left.
    #
    # :nodoc:
    def self.next_usable(queue : Array(Fallback), & : Fallback -> T) : {Fallback, T}? forall T
      while fallback = queue.shift?
        begin
          return {fallback, yield(fallback)}
        rescue error : ModelNotFoundError | ConfigurationError
          CrystalLLM.logger.warn { "CrystalLLM skipped fallback #{fallback.id}: #{error.message}" }
        end
      end
    end

    # :nodoc:
    def inspect_attributes
      {id: id, provider: provider, attempt: attempt}
    end

    # :nodoc:
    def initialize(*, id : String? = nil, provider : String | Symbol | Nil = nil, @model : Model? = nil,
                   @chat : Chat? = nil, @error : Exception? = nil, @from : Model? = nil, @to : Model? = nil,
                   @attempt : Int32? = nil, @streaming : Bool = false, @chunks_yielded : Bool = false,
                   @response : Message? = nil, @fallback_error : Exception? = nil,
                   @dropped_parameter : String? = nil)
      @id = id || @model.try(&.id)
      @provider = (provider || @model.try(&.provider)).try(&.to_s)
    end

    # :nodoc:
    def with_attempt(**attributes) : Fallback
      Fallback.new(**attributes, id: id, provider: provider, model: model)
    end

    # :nodoc:
    def finish(*, response : Message? = nil, fallback_error : Exception? = nil) : self
      @response = response
      @fallback_error = fallback_error
      self
    end

    # Returns whether the fallback happened during a streaming request.
    def streaming? : Bool
      streaming
    end

    # Returns whether the failed model already yielded stream chunks before
    # the fallback.
    def chunks_yielded? : Bool
      @chunks_yielded
    end

    # Returns true if the fallback attempt raised an error, false otherwise.
    def failed? : Bool
      !fallback_error.nil?
    end

    # Returns true if the fallback attempt produced a response without
    # error, false otherwise.
    def succeeded? : Bool
      !response.nil? && !failed?
    end
  end
end
