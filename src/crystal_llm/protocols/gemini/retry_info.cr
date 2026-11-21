# ported from lib/ruby_llm/protocols/gemini/retry_info.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Google says how long to wait in the error body, as a
      # google.rpc.RetryInfo detail, rather than in a header.
      #
      # :nodoc:
      module RetryInfo
        DURATION = /\A\d{1,12}(\.\d{1,9})?s\z/

        def retry_delay(response : Transport::Response) : Float64?
          retry_info_details(parse_error_body(response)).compact_map { |detail| retry_info_seconds(detail) }.max?
        end

        private def retry_info_details(body : JSON::Any?) : Array(Hash(String, JSON::Any))
          errors = retry_info_parts(body).compact_map { |part| part["error"]?.try(&.as_h?) }
          errors.flat_map { |error| (details = error["details"]?) ? (details.as_a? || [details]) : [] of JSON::Any }
            .compact_map(&.as_h?)
        end

        # The objects of a body, however deeply a streaming error nests them
        # in arrays.
        private def retry_info_parts(body : JSON::Any?) : Array(Hash(String, JSON::Any))
          return [] of Hash(String, JSON::Any) unless body

          if list = body.as_a?
            list.flat_map { |part| retry_info_parts(part) }
          else
            [body.as_h?].compact
          end
        end

        private def retry_info_seconds(detail : Hash(String, JSON::Any)) : Float64?
          delay = detail["retryDelay"]?.try(&.as_s?)
          delay.rchop('s').to_f64 if delay && delay.matches?(DURATION)
        end
      end
    end
  end
end
