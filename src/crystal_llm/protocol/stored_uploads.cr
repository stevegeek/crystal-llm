# ported from lib/ruby_llm/protocol/stored_uploads.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # Reuses the provider file an attachment's store recorded in an earlier
    # process. Before a process first reuses a file, the provider confirms
    # it still has it; a file that is missing or expired is uploaded again.
    #
    # :nodoc:
    class StoredUploads
      FILES = Support::ProcessCache({String, String, String}, UploadedFile).new(limit: 1024)

      # The files known to be deleted, so a chat that still holds one uploads
      # its attachment again.
      DELETED = Support::ProcessCache({String, String?, String}, Bool).new(limit: 1024)

      # The application's cross-process record of uploads, such as a
      # persistence layer's provider files table, told when a provider file is
      # deleted.
      abstract class Records
        abstract def forget(id : String, *, provider : String, account : String) : Nil
      end

      class_property records : Records? = nil

      def self.files : Support::ProcessCache({String, String, String}, UploadedFile)
        FILES
      end

      # Forgets the upload once the provider deleted it, or reports it no
      # longer has it. Returns the provider's response.
      def self.delete_file(provider : Provider, protocol : Protocol, file_id : String) : Transport::Response?
        id = protocol.parse_file_id(file_id)
        response = begin
          protocol.delete(file_id)
        rescue error : Error
          forget_file(provider, id) if protocol.missing_file?(error)
          raise error
        end
        forget_file(provider, id)
        response
      end

      def self.forget_file(provider : Provider, id : String) : Nil
        account = provider.account_identity
        DELETED.fetch({provider.slug, account, id}) { true }
        return unless account

        FILES.delete({provider.slug, account, id})
        records.try(&.forget(id, provider: provider.slug, account: account))
      end

      def self.deleted?(provider : Provider, id : String) : Bool
        DELETED.has_key?({provider.slug, provider.account_identity, id})
      end

      @account : String?

      def initialize(@provider : Provider, @store : Attachment::ProviderFileStore?)
        @account = @store ? @provider.account_identity : nil
      end

      def fetch(& : -> UploadedFile) : UploadedFile
        return yield unless @account

        stored_file || remember(yield)
      end

      def forget(upload : UploadedFile) : Nil
        account = @account
        store = @store
        return unless account && store

        FILES.delete(key(upload.id, account))
        store.forget(upload.id, provider: @provider.slug, account: account)
      end

      private def stored_file : UploadedFile?
        account = @account
        store = @store
        return unless account && store

        stored = store.fetch(provider: @provider.slug, account: account)
        return if stored.nil? || stored.expired?

        file = confirmed_file(stored.id, account)
        file unless file.nil? || file.expired?
      end

      private def confirmed_file(id : String, account : String) : UploadedFile?
        FILES.fetch(key(id, account)) { @provider.find_file(id) }
      rescue error
        CrystalLLM.logger.debug { "Uploading again: #{@provider.slug} could not find #{id} (#{error.message})" }
        nil
      end

      private def remember(upload : UploadedFile) : UploadedFile
        account = @account
        store = @store
        return upload unless account && store

        FILES.fetch(key(upload.id, account)) { upload }
        store.store(upload, provider: @provider.slug, account: account)
        upload
      end

      private def key(id : String, account : String) : {String, String, String}
        {@provider.slug, account, id}
      end
    end
  end
end
