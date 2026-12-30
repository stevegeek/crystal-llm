# ported from lib/ruby_llm/file_store/converters/ocr.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Converters
      # Reads scans, photos, and PDFs with `CrystalLLM.ocr`. Each file costs
      # one OCR request the first time the model reads or searches it, and
      # is kept after that. Register it in `Configuration#file_converters`
      # for the types it should read:
      #
      #     config.file_converters["image/*"] = CrystalLLM::FileStore::Converters::OCR.new
      #     config.file_converters["application/pdf"] = OCR.new(model: "mistral-ocr-latest")
      #
      # It takes the keywords of `CrystalLLM.ocr` (ruby_llm forwards any
      # options it is given).
      class OCR < Base
        @provider_options : Hash(String, JSON::Any)
        @metadata : Hash(String, JSON::Any)?

        # Creates a converter that calls `CrystalLLM.ocr` with these
        # options, such as *model*, *provider*, or *context*.
        def initialize(*, @model : String? = nil, @provider : String | Symbol | Nil = nil,
                       @assume_model_exists : Bool = false, @context : Context? = nil,
                       @pages : Array(Int32)? = nil, provider_options = nil, metadata = nil,
                       @owner : Accounting::Usage::Owner? = nil)
          @provider_options = Accounting::Fields.hash(provider_options).as(Hash(String, JSON::Any))
          @metadata = Accounting::Fields.hash?(metadata).as(Hash(String, JSON::Any)?)
        end

        # Returns the Markdown `CrystalLLM.ocr` reads from *attachment*.
        def call(attachment : Attachment) : String?
          CrystalLLM.ocr(attachment, model: @model, provider: @provider, assume_model_exists: @assume_model_exists,
            context: @context, pages: @pages, provider_options: @provider_options, metadata: @metadata,
            owner: @owner).markdown
        end
      end
    end
  end
end
