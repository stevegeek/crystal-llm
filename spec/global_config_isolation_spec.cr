# ported from spec/ruby_llm/global_config_isolation_spec.rb @ ruby_llm 2.2.3
#
# Many examples set CrystalLLM.config directly. A value left behind reaches
# every later example in the same process, so each example starts on the
# suite's own configuration (`CrystalLLM.reset_for_spec!` in spec_helper).
# Crystal's spec runner keeps definition order unless `--order random` is
# given; under a random order the second example still holds, it just
# proves less. The suite does not lower max_retries to 0 as upstream's
# does, so the second example compares with a fresh Configuration.

require "./spec_helper"

describe "CrystalLLM.config between examples" do
  it "lets an example change the global configuration" do
    CrystalLLM.config.max_retries = 5
    CrystalLLM.config.request_timeout = 1
    CrystalLLM.config.file_converters["text/x-isolation"] = ->(attachment : CrystalLLM::Attachment) { attachment.content }

    {CrystalLLM.config.max_retries, CrystalLLM.config.request_timeout}.should eq({5, 1})
  end

  it "starts the next example on the suite configuration" do
    defaults = CrystalLLM::Configuration.new

    {CrystalLLM.config.max_retries, CrystalLLM.config.request_timeout}
      .should eq({defaults.max_retries, defaults.request_timeout})
    CrystalLLM.config.file_converters.has_key?("text/x-isolation").should be_false
  end
end
