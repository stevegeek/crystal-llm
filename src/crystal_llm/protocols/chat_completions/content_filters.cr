# ported from lib/ruby_llm/protocols/chat_completions/content_filters.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Content filter verdicts as Azure reports them beside a completion:
      # prompt_filter_results and each choice's content_filter_results on
      # Chat Completions, a content_filters list on the Responses API.
      # Each category is an object with filtered and either a severity or
      # detected.
      module ContentFilters
        extend self

        def parse_content_filters(data : JSON::Any | Hash(String, JSON::Any)) : Array(ContentFilter)
          prompt = list(Support::JSONValue.dig?(data, "prompt_filter_results")).flat_map do |result|
            parse_filter_results(Support::JSONValue.dig?(result, "content_filter_results"), "prompt")
          end
          completion = parse_filter_results(
            Support::JSONValue.dig?(data, "choices", 0, "content_filter_results"), "completion")
          listed = list(Support::JSONValue.dig?(data, "content_filters")).flat_map do |result|
            parse_filter_results(Support::JSONValue.dig?(result, "content_filter_results"),
              Support::JSONValue.string?(Support::JSONValue.dig?(result, "source_type")))
          end
          prompt + completion + listed
        end

        def parse_filter_results(results : JSON::Any?, source : String?) : Array(ContentFilter)
          categories = results.try(&.as_h?)
          return [] of ContentFilter unless categories && source && ContentFilter::SOURCES.includes?(source)

          categories.flat_map do |category, verdicts|
            (verdicts.as_a? || [verdicts]).compact_map do |verdict|
              parse_verdict(verdict, category, source)
            end
          end
        end

        # Custom blocklists come as a list, one verdict for each blocklist.
        def parse_verdict(verdict : JSON::Any, category : String, source : String) : ContentFilter?
          fields = verdict.as_h?
          return unless fields && fields.has_key?("filtered")

          ContentFilter.new(source: source, category: category,
            severity: Support::JSONValue.string?(fields["severity"]?),
            filtered: fields["filtered"]?.try(&.raw) == true,
            detected: fields["detected"]?.try(&.as_bool?))
        end

        # Ruby's `Array(value)` over wire data.
        private def list(value : JSON::Any?) : Array(JSON::Any)
          return [] of JSON::Any unless value

          value.as_a? || [value]
        end
      end
    end
  end
end
