# ported from lib/ruby_llm/agent/model_options.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Agent
    # Decides what the `model` macro's options apply to. They belong to the
    # declared model, so a caller's `model:` replaces them along with it,
    # and a record on another model does not take them. A record being
    # created knows what its caller passed; a later one is judged by its
    # saved model.

    # :nodoc:
    DECLARED_WITH_MODEL = %w[provider protocol assume_model_exists]

    # :nodoc:
    def resolved_chat_kwargs(options : Hash(String, ChatOption)) : Hash(String, ChatOption)
      declared = self.class.chat_kwargs
      replaced = options.has_key?("model") && declared.has_key?("model")
      return declared.reject { |key, _| DECLARED_WITH_MODEL.includes?(key) }.merge(options) if replaced

      model = declared["model"]?
      return declared.merge(options) unless model.is_a?(Deferred)

      declared.merge({"model" => model.call(self).as(ChatOption)}).merge(options)
    end

    private def apply_chat_options(target : Chat | RecordHandle, options : Hash(String, ChatOption)) : Nil
      return if options.has_key?("model") || !target.is_a?(RecordHandle)
      return unless rails_chat_record?(target) && declared_model_on?(target)

      declared = self.class.chat_kwargs.reject { |key, _| options.has_key?(key) }
      if declared.has_key?("assume_model_exists")
        target.assume_model_exists = declared["assume_model_exists"] == true
      end
      if declared.has_key?("protocol")
        target.protocol ||= declared["protocol"].as?(String)
      end
    end

    private def declared_model_on?(record : RecordHandle) : Bool
      return true unless record.model_id

      declared_provider_on?(record) && declared_id_on?(record)
    end

    private def declared_provider_on?(record : RecordHandle) : Bool
      declared = self.class.chat_kwargs["provider"]?

      declared.nil? || record.provider.nil? || declared.to_s == record.provider.to_s
    end

    private def declared_id_on?(record : RecordHandle) : Bool
      declared = self.class.chat_kwargs["model"]?
      declared = declared.id if declared.is_a?(Model)
      return true if declared.nil? || declared.is_a?(Deferred) || declared == record.model_id
      return false unless declared.is_a?(String)

      provider = record.provider || self.class.chat_kwargs["provider"]?.as?(String)
      return true if Models::Aliases.resolve(declared, provider) == record.model_id

      Models.find(declared, provider: provider).id == record.model_id
    rescue ModelNotFoundError | ConfigurationError
      false
    end
  end
end
