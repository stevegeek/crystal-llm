# ported from lib/ruby_llm/attachment.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "uri"

module CrystalLLM
  # An Attachment is a file sent to the model alongside a message. The source
  # can be a local path, an http(s) URL, an IO, or a provider-managed
  # UploadedFile. `Chat#ask` builds attachments for you from its `with:`
  # option:
  #
  #     chat.ask "What's in this image?", with: "crystal_conf.jpg"
  #
  # Build one explicitly to return a file from a Tool:
  #
  #     CrystalLLM::Attachment.new(doc.download_path)
  #
  # Divergences from ruby_llm:
  # - `content` is a String holding the file's bytes as they are, which for
  #   anything but text need not be valid UTF-8 (as a binary String in Ruby);
  #   `content.to_slice` gives them as `Bytes`.
  # - `type`, `resolution`, and `processing` are Strings; `resolution:` and
  #   `processing:` take a String or a Symbol.
  # - Sources are typed (`Attachment::Source`). ActiveStorage sources belong
  #   to the Rails integration and have no counterpart here, so
  #   `active_storage?` and its helpers are not ported.
  # - `to_h` returns a `Hash(String, JSON::Any)`: a path or URL source is
  #   written as a String, and an IO or UploadedFile source, which JSON
  #   cannot carry, is left out (ruby_llm keeps the object in the Hash).
  # - Text given with a `charset` is decoded from it whenever it is not
  #   UTF-8; bytes the charset does not allow are dropped rather than
  #   replaced. Text without one has its invalid bytes replaced.
  # - The provider file store is an `Attachment::ProviderFileStore`
  #   (ruby_llm duck-types it).
  class Attachment
    include Support::Inspectable

    # What an attachment can be built from: a path or URL String, a Path, a
    # URI, an IO, or a provider-managed UploadedFile.
    alias Source = String | Path | URI | IO | UploadedFile

    # Where uploads of an attachment outlive the process. The persistence
    # integration sets one for files it keeps.
    #
    # :nodoc:
    abstract class ProviderFileStore
      abstract def fetch(*, provider : String, account : String) : UploadedFile?
      abstract def store(upload : UploadedFile, *, provider : String, account : String) : Nil
      abstract def forget(id : String, *, provider : String, account : String) : Nil
    end

    # The underlying source: a URI, Path, IO, or UploadedFile.
    getter source : URI | Path | IO | UploadedFile

    # The filename given at construction or derived from the source. May be
    # nil.
    getter filename : String?

    # The detected MIME type string, such as "image/png".
    getter mime_type : String

    # The requested media resolution: "low", "medium", "high", "ultra_high",
    # "original", or nil for the provider default.
    getter resolution : String?

    # Media resolutions accepted by `resolution:`.
    RESOLUTIONS = %w[low medium high ultra_high original]

    # How the model reads a video: "static", "agentic", or nil for the
    # provider default.
    getter processing : String?

    # Video processing modes accepted by `processing:`.
    PROCESSING_MODES = %w[static agentic]

    # :nodoc:
    ATTRIBUTE_ESCAPES = {"&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "'" => "&#39;", "\"" => "&quot;"}

    # :nodoc:
    CLOSING_FILE_TAG = %r{</(file)}i

    # File extensions recognized as document attachments when the MIME type
    # alone is inconclusive.
    DOCUMENT_EXTENSIONS = %w[
      doc docx dot key numbers odp ods odt pages pot pps ppt pptx rtf xls xlsx
    ]

    # How many leading bytes of a path or IO source are examined to find its
    # MIME type.
    #
    # :nodoc:
    SNIFF_BYTES = 4096

    @config : Configuration?
    @given_mime_type : String?
    @content : String?
    @content_normalized = false
    @partial = false
    @provider_uploads : Hash(String, UploadedFile)?

    # Normalizes what a message or operation was given as attachments into
    # an Array of Attachment: nil is none, a Hash groups sources under names
    # that are dropped, and an Array or a single source is taken as is.
    # Blank Strings and nils are skipped, built attachments are kept, and a
    # Hash inside an Array is read as `Attachment#to_h` data.
    #
    # :nodoc:
    def self.wrap(sources, *, config : Configuration? = nil) : Array(Attachment)
      case sources
      when Nil
        [] of Attachment
      when JSON::Any
        wrap_json(sources, config: config)
      when Hash
        wrapped = [] of Attachment
        sources.each_value { |group| wrapped.concat(wrap(group, config: config)) }
        wrapped
      when NamedTuple
        wrapped = [] of Attachment
        sources.each { |_, group| wrapped.concat(wrap(group, config: config)) }
        wrapped
      when Array
        wrapped = [] of Attachment
        sources.each do |source|
          coerce(source, config: config).try { |attachment| wrapped << attachment }
        end
        wrapped
      else
        wrapped = [] of Attachment
        Support::Utils.to_safe_array(sources).each do |source|
          coerce(source, config: config).try { |attachment| wrapped << attachment }
        end
        wrapped
      end
    end

    private def self.wrap_json(sources : JSON::Any, *, config : Configuration?) : Array(Attachment)
      case raw = sources.raw
      when Nil   then [] of Attachment
      when Hash  then wrap(raw, config: config)
      when Array then wrap(raw, config: config)
      else            wrap(raw.to_s, config: config)
      end
    end

    private def self.coerce(source, *, config : Configuration?) : Attachment?
      case source
      when Nil
        nil
      when Attachment
        source.with_default_config(config)
      when JSON::Any
        case raw = source.raw
        when Nil    then nil
        when Hash   then from_h(raw, config: config)
        when String then coerce(raw, config: config)
        else             raise ArgumentError.new("Cannot build an attachment from #{raw.inspect}")
        end
      when Hash
        from_h(source, config: config)
      when String
        source.strip.empty? ? nil : new(source, config: config)
      else
        if source.responds_to?(:to_attachment)
          source.to_attachment
        else
          new(source, config: config)
        end
      end
    end

    # Rebuilds an attachment from `Attachment#to_h` data. Raises KeyError
    # when the data names no source.
    #
    # :nodoc:
    def self.from_h(data : Hash(String, JSON::Any), *, config : Configuration? = nil) : Attachment
      source = Support::JSONValue.string?(data["source"])
      raise KeyError.new(%(Missing hash key: "source")) if source.nil?

      new(source, filename: Support::JSONValue.string?(data["filename"]?),
        mime_type: Support::JSONValue.string?(data["mime_type"]?),
        resolution: Support::JSONValue.string?(data["resolution"]?),
        processing: Support::JSONValue.string?(data["processing"]?), config: config)
    end

    # Creates an attachment from *source*: a file path, URL, IO, or
    # UploadedFile. Derives the filename from the source when *filename* is
    # not given, then detects the MIME type.
    #
    #     CrystalLLM::Attachment.new("diagram.png")
    #     CrystalLLM::Attachment.new(IO::Memory.new(data), filename: "report.pdf")
    #
    # *resolution* asks the provider to spend more or fewer tokens on an
    # image, video, or PDF. `:original` requests original image detail where
    # supported, or the highest available resolution. Providers without the
    # setting ignore it.
    #
    #     CrystalLLM::Attachment.new("page-3.png", resolution: :ultra_high)
    #
    # *processing* chooses how the model reads a video. `:static` samples
    # frames across the whole video up front. `:agentic` lets the model
    # navigate a long video and load only the parts it needs. Providers
    # without the setting ignore it.
    #
    #     CrystalLLM::Attachment.new("lecture.mp4", processing: :agentic)
    #
    # *mime_type* states the file's type, for a source CrystalLLM cannot tell
    # it from, such as an IO, instead of detecting it. A `charset` says how to
    # read text; `mime_type` leaves parameters out.
    #
    #     CrystalLLM::Attachment.new(io, filename: "export.csv", mime_type: "text/csv")
    #
    # *config* is the Configuration a URL source is downloaded with. It
    # defaults to that of the chat or operation the attachment is given to,
    # then to the global one.
    #
    # Paths and URLs must be trusted and authorized by the application. They
    # can be read or fetched during construction to detect the MIME type.
    # Validate upload parameters before passing them here: an unchecked String
    # can access local files or internal network endpoints.
    def initialize(source : Source, *, filename : String? = nil, mime_type : String? = nil,
                   resolution : String | Symbol | Nil = nil, processing : String | Symbol | Nil = nil,
                   config : Configuration? = nil)
      @source = Attachment.source_type_cast(source)
      @mime_type = "application/octet-stream"
      @resolution = check_option("resolution", resolution, RESOLUTIONS)
      @processing = check_option("processing", processing, PROCESSING_MODES)

      @config = config
      @filename = filename || source_filename

      @given_mime_type = mime_type
      @mime_type = media_type(mime_type) || determine_mime_type
    end

    # :nodoc:
    def config : Configuration
      @config || CrystalLLM.config
    end

    # :nodoc:
    def with_default_config(config : Configuration?) : self
      @config ||= config
      self
    end

    # :nodoc:
    def url? : Bool
      @source.is_a?(URI)
    end

    # :nodoc:
    def provider_file? : Bool
      @source.is_a?(UploadedFile)
    end

    # Files this attachment has been auto-uploaded to, keyed by provider and
    # credentials. Kept on the attachment so request-time preprocessing
    # uploads once per account while history keeps the original source.
    #
    # :nodoc:
    def provider_uploads : Hash(String, UploadedFile)
      @provider_uploads ||= {} of String => UploadedFile
    end

    # Where uploads of this attachment outlive the process.
    #
    # :nodoc:
    property provider_file_store : ProviderFileStore?

    # The key of the record a persistence layer keeps this attachment in.
    #
    # :nodoc:
    property blob_key : String?

    # :nodoc:
    def provider_file_id : String?
      (source = @source).is_a?(UploadedFile) ? source.id : nil
    end

    # :nodoc:
    def provider_file_uri : String?
      (source = @source).is_a?(UploadedFile) ? source.uri : nil
    end

    # :nodoc:
    def path? : Bool
      @source.is_a?(Path)
    end

    # :nodoc:
    def io_like? : Bool
      @source.is_a?(IO)
    end

    # Returns the raw bytes of the attachment as a String, fetching or
    # reading the source on the first call. Text content is returned as
    # valid UTF-8.
    #
    # Raises `CrystalLLM::Error` if the attachment is a provider-managed
    # file, which has no local content.
    def content : String?
      if provider_file?
        raise Error.new("Provider-managed file #{provider_file_id} cannot be read as inline attachment content")
      end

      @content = load_content if @content.nil?
      normalize_text_encoding
      @content
    end

    # :nodoc:
    def encoded : String
      Base64.strict_encode(content || "")
    end

    # :nodoc:
    def for_llm : String
      case type
      when "text"
        "<file name='#{escape_attribute(filename)}' mime_type='#{escape_attribute(mime_type)}'>" \
        "#{content.to_s.gsub(CLOSING_FILE_TAG) { |_, match| "<\\/#{match[1]}" }}</file>"
      else
        data_uri
      end
    end

    # :nodoc:
    def url_or_data_uri : String
      url? ? @source.to_s : data_uri
    end

    # Returns the attachment category as a String: "image", "video",
    # "audio", "pdf", "text", "document", or "unknown".
    def type : String
      return "image" if image?
      return "video" if video?
      return "audio" if audio?
      return "pdf" if pdf?
      return "text" if text?
      return "document" if document?

      "unknown"
    end

    # Returns whether the attachment is an image.
    def image? : Bool
      Files::MimeType.image?(mime_type)
    end

    # Returns whether the attachment is a video.
    def video? : Bool
      Files::MimeType.video?(mime_type)
    end

    # Returns whether the attachment is audio.
    def audio? : Bool
      Files::MimeType.audio?(mime_type)
    end

    # :nodoc:
    def format : String
      case mime_type
      when "audio/mpeg"
        "mp3"
      when "audio/wav", "audio/wave", "audio/x-wav"
        "wav"
      else
        mime_type.split('/').last
      end
    end

    # Returns whether the attachment is a PDF.
    def pdf? : Bool
      Files::MimeType.pdf?(mime_type)
    end

    # Returns whether the attachment is a non-PDF, non-text document format
    # such as Word or Excel, judged by MIME type or file extension.
    def document? : Bool
      return false if pdf? || text?

      Files::MimeType.document?(mime_type) || DOCUMENT_EXTENSIONS.includes?(extension)
    end

    # :nodoc:
    def extension : String?
      extension = File.extname(filename.to_s).lchop('.').downcase
      extension.empty? ? nil : extension
    end

    # Returns whether the attachment is textual, like source code or CSV.
    def text? : Bool
      Files::MimeType.text?(mime_type)
    end

    # Returns whether the attachment holds only the start of a text, the way
    # a chat with a file store sends a file longer than its inline limit (see
    # `Chat#with_file_store`). The whole file stays in the chat's files, and
    # the text says where. An attachment you make is never partial.
    def partial? : Bool
      @partial
    end

    # :nodoc:
    def mark_partial : self
      @partial = true
      self
    end

    # :nodoc:
    def to_h : Hash(String, JSON::Any)
      hash = {"type" => JSON::Any.new(type)}
      case source = @source
      when URI, Path then hash["source"] = JSON::Any.new(source.to_s)
      end
      filename.try { |value| hash["filename"] = JSON::Any.new(value) }
      @given_mime_type.try { |value| hash["mime_type"] = JSON::Any.new(value) }
      resolution.try { |value| hash["resolution"] = JSON::Any.new(value) }
      processing.try { |value| hash["processing"] = JSON::Any.new(value) }
      hash
    end

    # :nodoc:
    def byte_size : Int64?
      file_byte_size || loaded_byte_size || content_byte_size
    end

    private def escape_attribute(value : String?) : String
      value.to_s.gsub(/[&<>'"]/, ATTRIBUTE_ESCAPES)
    end

    private def check_option(name : String, value : String | Symbol | Nil, allowed : Array(String)) : String?
      return nil if value.nil?

      text = value.to_s
      return text if allowed.includes?(text)

      raise ArgumentError.new("#{name} must be one of #{allowed.join(", ")}, got #{value.inspect}")
    end

    private def data_uri : String
      "data:#{mime_type};base64,#{encoded}"
    end

    private def file_byte_size : Int64?
      case source = @source
      when UploadedFile then source.byte_size
      when Path         then File.size(source).to_i64
      when IO           then io_byte_size(source)
      end
    end

    private def io_byte_size(io : IO) : Int64?
      if io.responds_to?(:size)
        io.size.to_i64
      elsif io.responds_to?(:info)
        io.info.size.to_i64
      end
    end

    private def loaded_byte_size : Int64?
      @content.try(&.bytesize.to_i64)
    end

    private def content_byte_size : Int64?
      return nil if url?

      content.try(&.bytesize.to_i64)
    end

    private def load_content : String?
      case source = @source
      when URI  then fetch_content(source)
      when Path then File.read(source)
      when IO   then load_content_from_io(source)
      end
    end

    # Text is read as UTF-8: given a charset it is decoded from it, and bytes
    # that are not valid UTF-8 are replaced, so payloads serialize.
    private def normalize_text_encoding : Nil
      return if @content_normalized

      content = @content
      return unless content && text?

      content = decoded_text(content)
      @content = content.valid_encoding? ? content : content.scrub
      @content_normalized = true
    end

    private def decoded_text(bytes : String) : String
      charset = @given_mime_type.to_s.match(/charset="?([^";\s]+)/i).try(&.[1])
      return bytes if charset.nil? || charset.compare("utf-8", case_insensitive: true) == 0 ||
                      charset.compare("utf8", case_insensitive: true) == 0

      String.new(bytes.to_slice, charset, invalid: :skip)
    rescue ArgumentError
      bytes
    end

    private def media_type(mime_type : String?) : String?
      type = mime_type.to_s.split(';').first?.to_s.strip.downcase
      return if type.empty?

      type == "audio/x-wav" ? "audio/wav" : type
    end

    private def determine_mime_type : String
      source = @source
      if source.is_a?(UploadedFile)
        return media_type(source.mime_type) || Files::MimeType.for(nil, name: source.filename)
      end

      mime_type = Files::MimeType.for(leading_bytes, name: @filename)
      mime_type = content_mime_type(mime_type) if mime_type == "application/octet-stream"
      media_type(mime_type) || mime_type
    end

    # An IO's bytes were examined already, so it isn't read in full for a
    # second look.
    private def content_mime_type(mime_type : String) : String
      return mime_type if io_like?

      @content = load_content if @content.nil?
      Files::MimeType.for(@content.try(&.to_slice))
    end

    # The start of a path or IO source, to tell its type from. A URL is not
    # fetched for it, and an IO is left where it was.
    private def leading_bytes : Bytes?
      case source = @source
      when Path
        File.open(source) { |file| read_leading_bytes(file) }
      when IO
        if position = seek_position(source)
          begin
            read_leading_bytes(source)
          ensure
            source.pos = position
          end
        else
          source.peek.try(&.dup)
        end
      end
    end

    # Where a seekable IO stands, or nil for one that only reads forward.
    private def seek_position(io : IO) : Int64?
      io.pos.to_i64
    rescue IO::Error
      nil
    end

    private def read_leading_bytes(io : IO) : Bytes
      buffer = Bytes.new(SNIFF_BYTES)
      total = 0
      while total < buffer.size
        read = io.read(buffer[total..])
        break if read == 0

        total += read
      end
      buffer[0, total]
    end

    private def fetch_content(url : URI) : String
      String.new(Transport::Connection.download(url, config))
    end

    private def load_content_from_io(io : IO) : String
      begin
        io.rewind
      rescue IO::Error
        # An IO that only reads forward is read from where it stands.
      end
      io.gets_to_end
    end

    protected def self.source_type_cast(source : Source) : URI | Path | IO | UploadedFile
      case source
      when String
        source.matches?(%r{\Ahttps?://}i) ? URI.parse(source) : Path.new(source)
      else
        source
      end
    end

    private def source_filename : String?
      case source = @source
      when URI          then File.basename(source.path).delete('/')
      when UploadedFile then source.filename.to_s
      when Path         then source.basename
      when IO           then extract_filename_from_io(source)
      end
    end

    private def extract_filename_from_io(io : IO) : String
      if io.responds_to?(:path)
        File.basename(io.path.to_s)
      else
        "attachment"
      end
    end

    # :nodoc:
    def inspect_attributes
      source = @source
      {filename: filename, mime_type: mime_type, resolution: resolution, processing: processing,
       source: source.is_a?(IO) ? source.class.name : source.to_s}
    end
  end
end
