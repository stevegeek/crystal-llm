# ported from lib/ruby_llm/accounting/operation.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Accounting
    # Reads the Hash-like options of an entry point (`provider_options:`,
    # `metadata:`) as a `Hash(String, JSON::Any)`: a NamedTuple or a Hash
    # with any keys becomes one, keyed by `to_s`.
    #
    # Crystal-only: ruby_llm passes the Hash it was given.
    #
    # :nodoc:
    module Fields
      def self.hash(value : Nil) : Hash(String, JSON::Any)
        {} of String => JSON::Any
      end

      def self.hash(value : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        value
      end

      def self.hash(value : Hash | NamedTuple | JSON::Any) : Hash(String, JSON::Any)
        Support::JSONValue.any(value).as_h
      end

      def self.hash?(value) : Hash(String, JSON::Any)?
        value.nil? ? nil : hash(value)
      end
    end

    # The body the standalone operations share: resolve the model, open the
    # instrumentation event, attribute the provider call to its owner, and
    # report the result on the event. `run` takes the event fields particular
    # to the operation, in event order, and hands the block the provider and
    # the resolved model.
    #
    # *details* adds fields after the response model. *report* replaces the
    # reporting of an operation whose result does not read like the others.
    # `usage: false` leaves tokens and cost off the event. *resolved* takes a
    # Model already resolved, such as a fallback given as one, and skips the
    # lookup.
    #
    # Divergences from ruby_llm:
    # - The class is generic in the type of the operation's result, which is
    #   what *details* and *report* receive.
    # - *default* names the configuration option holding the default model
    #   (`:default_embedding_model`), read with `Configuration#[]?`.
    # - The block is captured, so it receives the provider and the model as
    #   block arguments and cannot `next`/`break` out to its caller.
    #
    # :nodoc:
    class Operation(T)
      alias Event = Support::Instrumentation::Payload

      @model : Model?
      @provider : Provider
      @category : String?
      @config : Configuration

      def initialize(@name : String, model : String?, *, @owner : Usage::Owner?, context : Context? = nil,
                     provider : String | Symbol | Nil = nil, assume_model_exists : Bool = false,
                     default : String | Symbol | Nil = nil, operation : String | Symbol | Nil = nil,
                     category : String | Symbol | Nil = nil, @usage : Bool = true,
                     @details : Proc(Event, T, Nil)? = nil, @report : Proc(Event, T, Nil)? = nil,
                     resolved : Model? = nil)
        @category = category.try(&.to_s)
        @config = context.try(&.config) || CrystalLLM.config
        CrystalLLM.deprecator.deprecated_model(resolved, config: @config) if resolved
        @model, @provider = if resolved
                              {resolved.as(Model?), Provider.resolve!(resolved.provider).new(@config)}
                            else
                              resolve(model, default, operation, provider: provider,
                                assume_model_exists: assume_model_exists)
                            end
      end

      def run(**fields, &block : Provider, Model? -> T) : T
        CrystalLLM.instrument("#{@name}.crystal_llm", payload(**fields), config: @config) do |event|
          result = Usage.owned_by(@owner) { block.call(@provider, @model) }
          report(event, result)
          result
        end
      end

      private def resolve(model : String?, default : String | Symbol | Nil, operation : String | Symbol | Nil, *,
                          provider : String | Symbol | Nil, assume_model_exists : Bool) : {Model?, Provider}
        default_model = default ? @config[default.to_s]? : nil
        if operation
          return Models.resolve(model, provider: provider, assume_model_exists: assume_model_exists, config: @config,
            operation: operation, default_model: default_model)
        end

        Models.resolve(model || default_model, provider: provider, assume_model_exists: assume_model_exists,
          config: @config)
      end

      private def payload(**fields) : Event
        model = @model
        event = Event.new
        event["provider"] = @provider.slug
        event["provider_class"] = @provider.name
        event["model"] = model.try(&.id)
        event["model_info"] = model
        fields.each { |key, value| event[key.to_s] = value }
        return event unless @usage

        tokens = Tokens.new
        event["tokens"] = tokens
        event["cost"] = if category = @category
                          Cost.new(tokens: tokens, model: model, category: category)
                        else
                          Cost.new(tokens: tokens, model: model)
                        end
        event
      end

      private def report(event : Event, result : T) : Nil
        if report = @report
          report.call(event, result)
          return
        end

        event["result"] = result
        event["response_model"] = result.responds_to?(:model) ? result.model : nil
        @details.try(&.call(event, result))
        return unless @usage

        event["tokens"] = result.tokens if result.responds_to?(:tokens)
        event["cost"] = result.cost if result.responds_to?(:cost)
      end
    end
  end
end
