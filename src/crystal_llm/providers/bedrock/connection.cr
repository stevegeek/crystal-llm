# ported from lib/ruby_llm/providers/bedrock/connection.rb @ ruby_llm 2.2.3
require "uri"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      # Keeps Bedrock's API paths under the configured endpoint. A leading
      # slash resolves against the host, which would drop the path of an
      # endpoint mounted behind a gateway.
      #
      # Divergence: Faraday keeps the query of a connection's base URL as
      # parameters of every request it sends. `Transport::Connection` drops
      # it when a path resolves against the base, so this connection adds the
      # base's query parameters a request's own path does not set.
      #
      # :nodoc:
      class Connection < Transport::Connection
        @base_params : Hash(String, String)

        def initialize(provider : Provider, config : Configuration, *, api_base : String? = nil,
                       signer : Transport::Signer? = nil)
          super(provider, config, api_base: api_base, signer: signer)
          @base_params = URI.parse(api_base || provider.api_base).query_params.to_h
        end

        protected def prepare(request : Transport::Request) : Nil
          super
          request.path = request.path.lchop('/')
          return if @base_params.empty?

          own = URI.parse(request.path).query_params
          @base_params.each do |name, value|
            request.params[name] = value unless own.has_key?(name) || request.params.has_key?(name)
          end
        end
      end
    end
  end
end
