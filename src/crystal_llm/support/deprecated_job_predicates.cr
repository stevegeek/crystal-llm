# ported from lib/ruby_llm/support/deprecated_job_predicates.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Support
    # The 1.x predicates of job-like results, kept through CrystalLLM 2.x.
    # Includers define `complete?` and `succeeded?`.
    #
    # :nodoc:
    module DeprecatedJobPredicates
      def done? : Bool
        warn_about_predicate("done?", "complete?")
        complete?
      end

      def completed? : Bool
        warn_about_predicate("completed?", "succeeded?")
        succeeded?
      end

      private def warn_about_predicate(name : String, replacement : String) : Nil
        CrystalLLM.deprecator.deprecate("#{self.class}##{name}", replacement: "#{self.class}##{replacement}",
          removal: "3.0")
      end
    end
  end
end
