# ported from lib/ruby_llm/protocol/compositions.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # Music and sound generation, served by the render_composition_payload,
    # composition_url, and parse_composition_response seams.
    #
    # :nodoc:
    module Compositions
      def compose(prompt : String, *, model : String?, duration : Float64? = nil, format : String? = nil,
                  with sources = nil, provider_options : Hash(String, JSON::Any) = {} of String => JSON::Any,
                  on_chunk : Proc(CompositionChunk, Nil)? = nil) : Composition
        on_chunk = guard_block(on_chunk)
        unsupported_operation("compose") do
          attachments = Attachment.wrap(sources, config: @config)
          payload = render_composition_payload(prompt, model: model, duration: duration, format: format,
            with: attachments, provider_options: provider_options)
          model, duration = composition_identity(payload, model: model, duration: duration)
          track_usage("composition", model_id: model) do
            if on_chunk
              stream_composition(payload, model: model, duration: duration, format: format) do |chunk|
                on_chunk.call(chunk)
              end
            else
              url = composition_url(model: model, duration: duration, format: format)
              response = post_composition(url, payload)
              parse_composition_response(response, model: model, duration: duration, format: format)
            end
          end
        end
      end

      # The model and length the payload asks for, which provider_options can
      # change, so the result and its usage name what was sent.
      def composition_identity(payload : Hash(String, JSON::Any), *, model : String?,
                               duration : Float64?) : {String?, Float64?}
        {model, duration}
      end

      def post_composition(url : String, payload : Hash(String, JSON::Any)) : Transport::Response
        @connection.post url, payload, usage: @usage_tracker
      end

      def stream_composition(payload : Hash(String, JSON::Any), *, model : String?, duration : Float64?,
                             format : String?, &_block : CompositionChunk ->) : Composition
        raise Error.new("#{@provider.name} doesn't support streaming music and sound with this protocol")
      end
    end
  end
end
