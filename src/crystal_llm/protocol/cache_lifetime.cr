# ported from lib/ruby_llm/protocol/cache_lifetime.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # Prompt cache APIs spell lifetimes as short strings such as "5m" and
    # "1h". A string column stores a duration as its digits, so digits in a
    # String count as seconds.
    #
    # :nodoc:
    module CacheLifetime
      UNITS = {"h" => 3600_i64, "m" => 60_i64}

      # Renders *ttl* in the largest whole unit: 3600 is "1h", 300 is "5m",
      # and 90 is "90s". A String that is not a number is returned as given.
      def self.render(ttl : String | Int | Float | Time::Span) : String
        seconds = case ttl
                  when String     then ttl.strip.to_f64?.try(&.to_i64)
                  when Time::Span then ttl.total_seconds.to_i64
                  else                 ttl.to_i64
                  end
        return ttl.to_s unless seconds

        unit = UNITS.find { |_, length| (seconds % length).zero? }
        unit ? "#{seconds // unit[1]}#{unit[0]}" : "#{seconds}s"
      end
    end
  end
end
