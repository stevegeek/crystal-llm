# ported from lib/ruby_llm/protocol/native_content.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # Decides which provider-native parts of an assistant message, such as
    # thinking signatures, raw content blocks, and continuations, replay to
    # the model a request goes to.
    #
    # :nodoc:
    module NativeContent
      # A thinking signature or a provider-shaped content block belongs to the
      # model that produced it, and one provider can serve models that do not
      # read each other's, so a message another model produced replays
      # without them. A message with no known producer replays as it is.
      private def foreign_native_content?(message : Message) : Bool
        return false unless message.role == "assistant" && carries_native_content?(message)

        producer = producing_entry(message)
        !producer.nil? && (producer.provider != @provider.slug || !current_model?(producer.model))
      end

      # Usage records the id a chat resolved its model to, and a message built
      # by hand may name the model by an alias of it.
      private def current_model?(model_id : String?) : Bool
        model = @model
        return true if model.nil? || model_id == model.id
        return false if model_id.nil?

        CrystalLLM.models.find(model_id, provider: @provider.slug, config: @config).id == model.id
      rescue ModelNotFoundError
        false
      end

      # Another model of this provider gets the raw content any of its models
      # reads, such as a tool search, and none of the producing model's own.
      private def without_foreign_native_content(message : Message) : Message
        portable = producer_slug(message) == @provider.slug ? portable_raw_content(message) : nil
        message.without_native_content(raw_content: portable)
      end

      # The part of *message*'s raw content every model of this provider
      # reads, or nil. Protocols that keep such content override it.
      private def portable_raw_content(message : Message) : JSON::Any?
        nil
      end

      private def carries_native_content?(message : Message) : Bool
        return true if message.thinking || message.raw_reasoning || message.raw_content || message.phase
        return true if message.continuation

        message.tool_call? && message.tool_calls.any?(&.thought_signature)
      end

      # Only a usage entry names the producer: a model id alone can belong
      # to several providers.
      private def producer_slug(message : Message) : String?
        producing_entry(message).try(&.provider)
      end

      private def producing_entry(message : Message) : Accounting::Usage::Entry?
        message.crystal_llm_usage_entries.reverse_each.find(&.succeeded?)
      end

      # A thinking signature can be another provider's opaque blob, and a
      # message restored without its usage could come from anyone, so a
      # protocol that verifies signatures gets back only its own.
      private def own_signature(message : Message) : String?
        signature = message.thinking.try(&.signature)
        signature if signature && producer_slug(message) == @provider.slug
      end
    end
  end
end
