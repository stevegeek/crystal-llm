# ported from lib/ruby_llm/ocr.rb @ ruby_llm 2.3.0
module CrystalLLM
  # An OCR is the text a document AI model extracted from a file.
  # `CrystalLLM.ocr` returns one. Each page carries the extracted markdown
  # along with any images and tables the provider reports.
  #
  #     ocr = CrystalLLM.ocr("contract.pdf")
  #     ocr.markdown             # => "# Contract\n\n..."
  #     ocr.pages.first.markdown # => "# Contract\n..."
  class OCR
    include Support::Inspectable
    include Accounting::Usage::Result

    # One page of an OCR result: the zero-based page *index*, the extracted
    # *markdown*, and the *images* and *tables* the provider reports for the
    # page, or nil when it reports none. *raw* holds the provider's
    # unmodified page hash, including any fields beyond these.
    struct Page
      getter index : Int32
      getter markdown : String?
      getter images : JSON::Any?
      getter tables : JSON::Any?
      getter raw : JSON::Any?

      def initialize(*, index : Int = 0, @markdown : String? = nil, images = nil, tables = nil, raw = nil)
        @index = index.to_i32
        @images = images.nil? ? nil : Support::JSONValue.presence(Support::JSONValue.any(images))
        @tables = tables.nil? ? nil : Support::JSONValue.presence(Support::JSONValue.any(tables))
        @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
      end

      def_equals_and_hash index, markdown, images, tables, raw
    end

    # The id of the model that performed the OCR.
    getter model : String?

    # The provider's usage block for the request, such as the number of
    # pages processed, or nil when the provider does not report one.
    #
    # :nodoc:
    getter usage : JSON::Any?

    # The provider's raw response hash.
    getter raw : JSON::Any?

    @page_hashes : Array(JSON::Any | Page)
    @pages : Array(Page)? = nil

    # Extracts the text of *file* and returns an OCR result. Most code calls
    # this through `CrystalLLM.ocr`. The file may be a path, URL, IO object,
    # or Attachment; accepted document and image formats depend on the
    # provider.
    #
    # *model* selects the OCR model and defaults to the configured
    # `default_ocr_model`. *provider* forces a specific provider, and
    # *assume_model_exists* skips the registry lookup. *context* supplies a
    # Context whose configuration replaces the global one. *metadata* is
    # included in the instrumentation payload. *pages* limits the read to
    # the given zero-based page indexes. *provider_options* merges options
    # into the request in the provider's own vocabulary, such as Mistral's
    # `include_image_base64:` or `table_format:`. *owner* attributes the
    # usage to a record, such as a user, and wins over
    # `CrystalLLM.with_owner`.
    #
    #     CrystalLLM.ocr("report.pdf")
    #     CrystalLLM.ocr("https://example.com/scan.png")
    #     CrystalLLM.ocr("report.pdf", pages: [0, 1], provider_options: {table_format: "html"})
    #
    # Raises `CrystalLLM::ModelNotFoundError` if *model* is not in the
    # registry, and `CrystalLLM::Error` when the provider has no OCR
    # support.
    def self.ocr(file : Protocol::FileSource,
                 *,
                 model : String? = nil,
                 provider : String | Symbol | Nil = nil,
                 assume_model_exists : Bool = false,
                 context : Context? = nil,
                 pages : Array(Int32)? = nil,
                 provider_options = nil,
                 metadata = nil,
                 owner : Accounting::Usage::Owner? = nil) : OCR
      provider_options = Accounting::Fields.hash(provider_options)
      Accounting::Operation(OCR).new(
        "ocr", model, default: :default_ocr_model, usage: false, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner
      ).run(pages: pages.try { |indexes| Support::JSONValue.any(indexes) }, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, ocr_model|
        provider_instance.ocr(file, model: ocr_model, pages: pages, provider_options: provider_options)
      end
    end

    # :nodoc:
    def initialize(*, pages, @model : String?, usage = nil, raw = nil)
      @page_hashes = OCR.page_list(pages)
      @usage = usage.nil? ? nil : Support::JSONValue.presence(Support::JSONValue.any(usage))
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
    end

    # Ruby's `Array(pages)`: nil is no page, one page is a list of one.
    #
    # :nodoc:
    def self.page_list(pages : Nil) : Array(JSON::Any | Page)
      [] of JSON::Any | Page
    end

    # :ditto:
    def self.page_list(pages : Page) : Array(JSON::Any | Page)
      [pages] of JSON::Any | Page
    end

    # :ditto:
    def self.page_list(pages : JSON::Any) : Array(JSON::Any | Page)
      case raw = pages.raw
      when Nil   then page_list(nil)
      when Array then raw.map(&.as(JSON::Any | Page))
      else            [pages] of JSON::Any | Page
      end
    end

    # :ditto:
    def self.page_list(pages : Hash | NamedTuple) : Array(JSON::Any | Page)
      [Support::JSONValue.any(pages)] of JSON::Any | Page
    end

    # :ditto:
    def self.page_list(pages : Enumerable) : Array(JSON::Any | Page)
      pages.map { |page| (page.is_a?(Page) ? page : Support::JSONValue.any(page)).as(JSON::Any | Page) }.to_a
    end

    # Returns the pages of the document as an array of Page structs.
    def pages : Array(Page)
      @pages ||= @page_hashes.map_with_index do |page, position|
        next page if page.is_a?(Page)

        Page.new(
          index: Support::JSONValue.integer?(page["index"]?) || position,
          markdown: Support::JSONValue.string?(page["markdown"]?),
          images: page["images"]?,
          tables: page["tables"]?,
          raw: page
        )
      end
    end

    # Returns the markdown of every page, joined with blank lines.
    def markdown : String
      pages.compact_map(&.markdown).join("\n\n")
    end

    # :nodoc:
    def inspect_attributes
      {model: model, pages: pages.size}
    end
  end
end
