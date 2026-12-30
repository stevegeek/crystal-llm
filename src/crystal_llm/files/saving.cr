# ported from lib/ruby_llm/files/saving.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Files
    # The `#save` every complete downloadable result shares. Includers supply
    # `#to_blob` (`Bytes` or `String`) and document `#save` in their own terms.
    #
    # :nodoc:
    module Saving
      def save(path : String | Path) : String | Path
        File.write(File.expand_path(path.to_s, home: true), to_blob)
        path
      end
    end
  end
end
