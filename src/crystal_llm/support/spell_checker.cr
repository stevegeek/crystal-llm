# Crystal-only helper: Ruby's DidYouMean::SpellChecker, which ruby_llm uses to
# suggest the tools a model may have meant. Crystal's standard library has
# only `Levenshtein.find`, which returns one word.
require "levenshtein"

module CrystalLLM
  module Support
    # Suggests the words of a dictionary that a misspelled word is closest
    # to, the way Ruby's `DidYouMean::SpellChecker#correct` does: words that
    # are similar enough by Jaro-Winkler distance, best first, kept when they
    # are a few edits away.
    #
    # :nodoc:
    class SpellChecker
      def initialize(@dictionary : Array(String))
      end

      def correct(input : String) : Array(String)
        input = input.downcase
        threshold = input.size > 3 ? 0.834 : 0.77
        words = @dictionary.select { |word| jaro_winkler(word.downcase, input) >= threshold }
        words.reject! { |word| word == input }
        words = words.sort_by { |word| -jaro_winkler(word, input) }

        threshold = (input.size * 0.25).ceil.to_i
        corrections = words.select { |word| Levenshtein.distance(word.downcase, input) <= threshold }
        return corrections unless corrections.empty?

        words.select do |word|
          word = word.downcase
          Levenshtein.distance(word, input) < {input.size, word.size}.min
        end.first(1)
      end

      private def jaro_winkler(first : String, second : String) : Float64
        distance = jaro(first, second)
        return distance unless distance > 0.7

        shorter, longer = first.size < second.size ? {first, second} : {second, first}
        prefix = 0
        shorter.each_char_with_index do |char, index|
          break unless char == longer[index] && prefix < 4

          prefix += 1
        end
        distance + prefix * 0.1 * (1 - distance)
      end

      private def jaro(first : String, second : String) : Float64
        shorter, longer = (first.size > second.size ? {second, first} : {first, second}).map(&.chars)
        return 0.0 if shorter.empty?

        range = {longer.size // 2 - 1, 0}.max
        matched = Array(Bool).new(longer.size, false)
        shorter_matches = [] of Char
        shorter.each_with_index do |char, index|
          low = {index - range, 0}.max
          high = {index + range, longer.size - 1}.min
          (low..high).each do |position|
            next if matched[position] || longer[position] != char

            matched[position] = true
            shorter_matches << char
            break
          end
        end
        matches = shorter_matches.size
        return 0.0 if matches.zero?

        longer_matches = [] of Char
        longer.each_with_index { |char, index| longer_matches << char if matched[index] }
        transpositions = shorter_matches.zip(longer_matches).count { |a, b| a != b } // 2
        (matches / shorter.size + matches / longer.size + (matches - transpositions) / matches) / 3.0
      end
    end
  end
end
