# ported from lib/ruby_llm/protocol/stored_uploads.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Protocol
    # Reuses the provider file an attachment's store recorded in an earlier
    # process. Before a process first reuses a file, the provider confirms
    # it still has it; a file that is missing or expired is uploaded again.
    #
    # :nodoc:
    class StoredUploads
      FILES = Support::ProcessCache({String, String, String}, UploadedFile).new(limit: 1024)

      def self.files : Support::ProcessCache({String, String, String}, UploadedFile)
        FILES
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
