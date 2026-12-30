# ported from lib/ruby_llm/test_helper/stray_request_error.rb @ ruby_llm 2.3.0
module CrystalLLM
  module TestHelper
    # Raised when a test that called `TestHelper#prevent_stray_requests`
    # makes a request nothing stubs.
    #
    # It is not a `CrystalLLM::Error`, so an application's
    # `rescue error : CrystalLLM::Error` cannot swallow it and pass the test.
    # Divergence from ruby_llm: there it also escapes `rescue => e`, being no
    # StandardError. Crystal has no such split, so a bare `rescue` catches it.
    class StrayRequestError < Exception
    end
  end
end
