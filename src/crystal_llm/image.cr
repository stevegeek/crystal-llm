# ported from lib/ruby_llm/image.rb @ ruby_llm 2.3.0
require "base64"

module CrystalLLM
  # An Image is a generated or edited image. Save it to a file with `#save`
  # or read its bytes with `#to_blob`. Both handle hosted URLs and inline
  # data.
  #
  #     image = CrystalLLM.paint("a sunset over mountains in watercolor style")
  #     image.save("sunset.png")
  #
  # Divergence from ruby_llm: `paint` without *count* returns one Image, and
  # with *count* an Array of Images, so each call has one return type
  # (ruby_llm returns an Array only when the provider sent several images).
  class Image
    include Support::Inspectable
    include Files::Saving
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # What a paint request gives back: one image, several, or none.
    #
    # :nodoc:
    alias Painted = Image | Array(Image) | Nil

    # The URL of the hosted image, for providers that return one, or nil.
    getter url : String?

    # The Base64-encoded image data, for providers that return the image
    # inline, or nil.
    getter data : String?

    # The MIME type of the image data, such as `"image/png"`.
    getter mime_type : String?

    # The provider's rewritten version of the prompt, when reported.
    getter revised_prompt : String?

    # The id of the model that generated the image.
    getter model : String?

    @raw_usage : Hash(String, JSON::Any)
    @tokens : Tokens? = nil
    @config : Configuration? = nil

    # Generates an image from *prompt* and returns an Image. Most code
    # calls this through `CrystalLLM.paint`.
    #
    # *model* selects the image model and defaults to the configured
    # `default_image_model`. *provider* forces a specific provider, and
    # *assume_model_exists* skips the registry lookup, which is useful
    # for custom endpoints. *size* requests dimensions on models that
    # support it. *count* asks for several images in one request, returning
    # an Array of Images instead of one. *with* passes one or more source
    # images for editing, and *mask* constrains which parts of the image
    # may change. *provider_options* takes options in the provider's
    # request vocabulary and merges them into the request as-is.
    # *context* supplies a Context whose configuration replaces the
    # global one. *metadata* is included in the instrumentation payload.
    # *owner* attributes the usage to a record, such as a user, and wins
    # over `CrystalLLM.with_owner`.
    #
    #     image = CrystalLLM.paint("A small watercolor robot", model: "gpt-image-2")
    #
    #     images = CrystalLLM.paint("A small watercolor robot", count: 4)
    #     images.each_with_index { |image, i| image.save("robot-#{i}.png") }
    #
    #     CrystalLLM.paint(
    #       "Turn the logo green and keep the background transparent",
    #       model: "gpt-image-2",
    #       with: "logo.png"
    #     )
    #
    # Providers that cannot generate several images in one request raise
    # ArgumentError when *count* is above 1.
    #
    # *fallbacks* lists models to try, in order, when the request fails
    # with one of the errors `Chat#with_fallbacks` moves on from by default,
    # such as a rate limit or an overloaded provider. Each is a model id or
    # a Model, and gets the same request. A fallback whose model can't be
    # found is skipped. Each attempt has its own `image.crystal_llm` event
    # and usage entry.
    #
    #     CrystalLLM.paint("A small watercolor robot", model: "gpt-image-2",
    #       fallbacks: ["gemini-3.1-flash-image"])
    #
    # Raises Error when the provider answers without an image.
    def self.paint(prompt : String,
                   *,
                   model : String? = nil,
                   provider : String | Symbol | Nil = nil,
                   assume_model_exists : Bool = false,
                   size : String? = nil,
                   context : Context? = nil,
                   with sources = nil,
                   mask = nil,
                   provider_options = nil,
                   metadata = nil,
                   owner : Accounting::Usage::Owner? = nil,
                   fallbacks = nil) : Image
      painted = request(prompt, model: model, provider: provider, assume_model_exists: assume_model_exists,
        size: size, count: nil, context: context, with: sources, mask: mask, provider_options: provider_options,
        metadata: metadata, owner: owner, fallbacks: fallbacks)
      image = painted.is_a?(Array) ? painted.first? : painted
      image || raise Error.new("The provider returned no image")
    end

    # :ditto:
    def self.paint(prompt : String,
                   *,
                   count : Int32,
                   model : String? = nil,
                   provider : String | Symbol | Nil = nil,
                   assume_model_exists : Bool = false,
                   size : String? = nil,
                   context : Context? = nil,
                   with sources = nil,
                   mask = nil,
                   provider_options = nil,
                   metadata = nil,
                   owner : Accounting::Usage::Owner? = nil,
                   fallbacks = nil) : Array(Image)
      painted = request(prompt, model: model, provider: provider, assume_model_exists: assume_model_exists,
        size: size, count: count, context: context, with: sources, mask: mask, provider_options: provider_options,
        metadata: metadata, owner: owner, fallbacks: fallbacks)
      case painted
      in Array(Image) then painted
      in Image        then [painted]
      in Nil          then [] of Image
      end
    end

    # Runs one paint request, moving through *fallbacks* as ruby_llm's
    # `Image.paint` does, and returns what the provider gave back.
    #
    # :nodoc:
    def self.request(prompt : String, *, model : String?, provider : String | Symbol | Nil,
                     assume_model_exists : Bool, size : String?, count : Int32?, context : Context?,
                     with sources, mask, provider_options, metadata, owner : Accounting::Usage::Owner?,
                     fallbacks) : Painted
      provider_options = Accounting::Fields.hash(provider_options)
      metadata = Accounting::Fields.hash?(metadata)
      queue = fallback_queue(fallbacks)
      operation = painting(model, provider: provider, assume_model_exists: assume_model_exists, context: context,
        owner: owner)
      loop do
        return with_fallback_ready(queue) do
          operation.run(prompt: prompt, size: size, count: count, provider_options: provider_options,
            metadata: metadata) do |provider_instance, image_model|
            provider_instance.paint(prompt, model: image_model, size: size, count: count, with: sources,
              mask: mask, provider_options: provider_options)
          end
        end
      rescue error : Exception
        raise error unless Fallback.error?(error, Fallback::DEFAULT_ERRORS)

        usable = Fallback.next_usable(queue) do |fallback|
          painting(fallback.id, provider: fallback.provider, context: context, owner: owner,
            resolved: fallback.model)
        end
        raise error unless usable

        operation = usable[1]
      end
    end

    private def self.fallback_queue(fallbacks) : Array(Fallback)
      queue = [] of Fallback
      case fallbacks
      when Nil
      when Array, Tuple
        fallbacks.each { |fallback| queue.concat(fallback_queue(fallback)) }
      else
        queue << Fallback.build(fallbacks)
      end
      queue
    end

    # While a fallback is left, a timeout, a failed connection, or a long
    # retry wait moves on to it instead of retrying the same model, as
    # `Chat#with_fallbacks` does. Every error the transport retries is one
    # paint falls back on, so the fallback takes each of them.
    private def self.with_fallback_ready(queue : Array(Fallback), & : -> Painted) : Painted
      return yield if queue.empty?

      Transport::Connection.with_fallback_ready(->(_error : Error) { true }) { yield }
    end

    private def self.painting(model : String?, *, provider : String | Symbol | Nil, context : Context?,
                              owner : Accounting::Usage::Owner?, assume_model_exists : Bool = false,
                              resolved : Model? = nil) : Accounting::Operation(Painted)
      report = ->(event : Support::Instrumentation::Payload, result : Painted) do
        images = case result
                 in Array(Image) then result
                 in Image        then [result]
                 in Nil          then [] of Image
                 end
        event["result"] = result
        event["response_model"] = images.first?.try(&.model)
        event["tokens"] = Tokens.aggregate(images.map(&.tokens.as(Tokens?)))
        event["cost"] = Cost.aggregate(images.map(&.cost.as(Cost?)))
        nil
      end
      Accounting::Operation(Painted).new(
        "image", model, default: :default_image_model, category: :images, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner, resolved: resolved,
        report: report
      )
    end

    # Set by the protocol that generated the image, so a Context's
    # connection settings reach `#to_blob`.
    #
    # :nodoc:
    def config=(config : Configuration?)
      @config = config
    end

    # :nodoc:
    def config : Configuration
      @config || CrystalLLM.config
    end

    # :nodoc:
    def initialize(*, @url : String? = nil, @data : String? = nil, @mime_type : String? = nil,
                   @revised_prompt : String? = nil, @model : String? = nil, usage = nil)
      @raw_usage = Accounting::Fields.hash(usage)
    end

    # Returns true if the image holds inline Base64 data, false otherwise.
    def base64? : Bool
      !@data.nil?
    end

    # Returns the raw binary image bytes, decoding `#data` when present or
    # downloading from `#url` otherwise.
    #
    #     image_bytes = image.to_blob
    def to_blob : Bytes
      if data = @data
        Base64.decode(data)
      elsif url = @url
        Transport::Connection.download(url, config)
      else
        raise Error.new("Image has neither data nor a URL")
      end
    end

    # Returns a Tokens with usage across every provider attempt. Its fields
    # are nil when none were reported.
    #
    #     image.tokens.input
    #     image.tokens.output
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      @tokens ||= Tokens.new(
        input: Support::JSONValue.integer?(@raw_usage["input_tokens"]?),
        output: Support::JSONValue.integer?(@raw_usage["output_tokens"]?),
        cache_read: Support::JSONValue.integer?(@raw_usage["cache_read_tokens"]?),
        reported_cost: Support::JSONValue.float?(@raw_usage["cost"]?)
      )
    end

    # Returns a Cost across every provider attempt, using reported prices
    # when available and registry pricing otherwise.
    #
    #     image.cost.total
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: model_info, category: "images", input_details: input_tokens_details,
        output_details: output_tokens_details)
    end

    # Returns the image's Model from its provider's registry, falling back
    # to the requested model when the response ID is unknown. Images built
    # without a request look up `#model`, or return nil if unknown.
    def model_info : Model?
      model ? super : nil
    end

    private def input_tokens_details : Hash(String, JSON::Any)?
      @raw_usage["input_tokens_details"]?.try(&.as_h?)
    end

    private def output_tokens_details : Hash(String, JSON::Any)?
      @raw_usage["output_tokens_details"]?.try(&.as_h?)
    end

    # :nodoc:
    def inspect_attributes
      {
        model:          model,
        mime_type:      mime_type,
        url:            url,
        data:           data.try { |data| "#{data.bytesize} bytes" },
        revised_prompt: revised_prompt,
      }
    end
  end
end
