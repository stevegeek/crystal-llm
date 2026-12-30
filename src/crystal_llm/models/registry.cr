# ported from lib/ruby_llm/models/registry.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Models
    # Reads and writes model registries: the cache file, a custom store, and
    # the published catalog.
    #
    # :nodoc:
    module Registry
      PUBLISHED_URL = "https://rubyllm.com/models.json"

      # A custom model-registry store, for `Configuration#model_registry_store`.
      #
      # ruby_llm duck-types the store: it must respond to `read` and may
      # respond to `write(registry)` and `description`. Here a store is a
      # subclass that defines `read`, and may define:
      #
      #     def write(registry : CrystalLLM::Models) : Nil
      #     def description : String
      #
      # A store without `write` is read-only.
      abstract class Store
        # Returns the registry's Model entries.
        abstract def read : Array(Model)
      end

      # The registry as a JSON file, with the ETag of the catalog it came from
      # beside it.
      class FileStore
        getter path : String

        def initialize(path : String | Path | File)
          @path = path.is_a?(File) ? path.path : path.to_s
          raise ModelRegistryError.new("A model registry file path is required") if @path.empty?
        end

        def read : Array(Model)?
          Registry.read(path)
        end

        def etag : String?
          return nil unless File.file?(path)

          value = File.read(etag_path).strip
          value.empty? ? nil : value
        rescue File::NotFoundError
          nil
        rescue e : IO::Error
          raise ModelRegistryError.new("Could not read the model registry ETag from #{etag_path}: #{e.message}")
        end

        def write(models : Array(Model), *, etag : String? = nil) : Array(Model)
          Dir.mkdir_p(File.dirname(path))
          atomic_write(path, Registry.pretty_json(models))
          write_etag(etag)
          models
        end

        private def etag_path : String
          "#{path}.etag"
        end

        private def write_etag(etag : String?) : Nil
          if etag
            atomic_write(etag_path, "#{etag}\n")
          else
            File.delete?(etag_path)
          end
        end

        private def atomic_write(destination : String, contents : String) : Nil
          directory = File.dirname(destination)
          temporary = File.tempname(File.basename(destination), ".tmp", dir: directory)
          begin
            # A new registry is created with the default mode, so the process
            # umask applies and other users can read it.
            File.open(temporary, "w", perm: File::Permissions.new(0o666)) do |file|
              file.write(contents.to_slice)
              file.flush
              file.fsync
            end
            # An existing registry keeps the mode it has.
            File.chmod(temporary, File.info(destination).permissions) if File.exists?(destination)
            replace_file(temporary, destination)
          ensure
            File.delete?(temporary)
          end
        end

        private def replace_file(source : String, destination : String) : Nil
          File.rename(source, destination)
        rescue File::AccessDeniedError | File::AlreadyExistsError
          File.delete?(destination)
          File.rename(source, destination)
        end
      end

      # The catalog published for every installation.
      class PublishedSource
        # What a fetch brought back: the models (nil when the catalog has not
        # changed), the catalog's ETag, and whether it was unchanged.
        class Result
          property models : Array(Model)?
          property etag : String?
          property not_modified : Bool

          def initialize(@models : Array(Model)?, @etag : String?, @not_modified : Bool)
          end
        end

        # The reply to the catalog request.
        record Response, status : Int32, etag : String?, body : JSON::Any?

        getter url : String

        def initialize(@url : String = PUBLISHED_URL)
        end

        def fetch(*, etag : String? = nil) : Result
          response = get(etag)

          return Result.new(nil, response.etag || etag, true) if response.status == 304

          models = Registry.models_from_data(response.body, source: url)
          raise ModelRegistryError.new("Published model registry is empty") if models.empty?

          Result.new(models, response.etag, false)
        rescue e : ModelRegistryError
          raise e
        rescue e
          raise ModelRegistryError.new("Could not refresh the model registry from #{url}: #{e.message}")
        end

        # The catalog request: a plain GET that sends *etag* as
        # `If-None-Match`, so an unchanged catalog answers 304 with no body.
        protected def get(etag : String?) : Response
          connection = Transport::Connection.basic do |faraday|
            faraday.use Transport::JsonResponse
          end
          response = connection.get(url) do |request|
            request.headers["If-None-Match"] = etag if etag
          end
          Response.new(response.status, response.headers["etag"]?, Support::JSONValue.presence(response.body))
        end
      end

      def self.read(file : String) : Array(Model)?
        data = JSON.parse(File.read(file))
        models_from_data(data, source: file)
      rescue File::NotFoundError
        nil
      rescue e : JSON::ParseException
        raise ModelRegistryError.new("Invalid model registry JSON in #{file}: #{e.message}")
      rescue e : IO::Error
        raise ModelRegistryError.new("Could not read the model registry from #{file}: #{e.message}")
      rescue e : ArgumentError | TypeCastError
        raise ModelRegistryError.new("Invalid model registry entry in #{file}: #{e.message}")
      end

      def self.models_from_data(data : JSON::Any?, *, source : String? = nil) : Array(Model)
        entries = data.try(&.as_a?)
        unless entries
          location = source ? " in #{source}" : ""
          raise ModelRegistryError.new("Model registry#{location} must be a JSON array")
        end

        entries.map do |entry|
          Model.new(entry.as_h? || raise ArgumentError.new("a model entry must be a JSON object"))
        end
      end

      def self.models_from_data(data : Array(Model), *, source : String? = nil) : Array(Model)
        data
      end

      def self.pretty_json(models : Array(Model)) : String
        "#{models.map(&.to_h).to_pretty_json}\n"
      end

      def self.cache_path : String?
        Support::Utils.cache_directory.try { |directory| File.join(directory, "models.json") }
      end
    end
  end
end
