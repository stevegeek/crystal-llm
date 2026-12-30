# ported from spec/ruby_llm/prompt_spec.rb @ ruby_llm 2.3.0.
#
# ruby_llm writes each example's templates to a temporary directory; prompts
# are compiled in here, so the templates live in spec/fixtures/prompts: `app`
# stands for the application's directory and `engine` for one an engine
# adds. Where upstream examples reuse a name with different contents, the
# fixtures name them apart. Not ported: "renders UTF-8 text under an ASCII
# locale" (Crystal has no default external encoding; the UTF-8 example below
# covers the text), "keeps long invalid names ... in local_assigns only" (the
# names are checked while compiling, where no regular expression can run
# away), and "does not leak locals into a partial" (an undeclared local does
# not compile).

require "./spec_helper"

CrystalLLM::Prompt.add_root "spec/fixtures/prompts/app"
CrystalLLM::Prompt::Roots << "spec/fixtures/prompts/engine"
CrystalLLM::Prompt::Roots.push "spec/fixtures/prompts/absent"

# An application constant a template names, as ruby_llm's example stubs one.
class Chat
  def self.label : String
    "application chat"
  end
end

describe CrystalLLM::Prompt do
  describe ".render" do
    it "renders a prompt with locals" do
      CrystalLLM::Prompt.render("friend", name: "Andrey").should eq("Hello, Andrey!")
    end

    it "renders a nested prompt path" do
      CrystalLLM::Prompt.render("work_assistant/instructions", user: "Bob").should eq("You assist Bob.")
    end

    it "renders UTF-8 text" do
      CrystalLLM::Prompt.render("accueil", name: "Zoé").should eq("Vous êtes Zoé.")
    end

    it "renders without locals" do
      CrystalLLM::Prompt.render("simple").should eq("Just a static prompt.")
    end

    it "raises PromptNotFoundError for missing prompts" do
      expect_raises(CrystalLLM::PromptNotFoundError) { CrystalLLM::Prompt.render("nonexistent") }
    end

    it "resolves constants from the top level, not from CrystalLLM" do
      CrystalLLM::Prompt.render("chat").should eq("application chat")
    end
  end

  describe ".path" do
    it "exposes the path a name resolves to" do
      CrystalLLM::Prompt.path("greeting").should eq("spec/fixtures/prompts/app/greeting.txt.ecr")
      CrystalLLM::Prompt.render("greeting", name: "Andrey").should eq("Hi Andrey, welcome!")
    end
  end

  describe "partials" do
    it "renders a partial from the current prompt directory" do
      CrystalLLM::Prompt.render("work_assistant/greet", name: "Ada").should eq("Hello.\nBe kind to Ada.")
    end

    it "does not fall back to the prompt root for a bare name" do
      expect_raises(CrystalLLM::PromptNotFoundError, %r{bare_fallback/_tone\.txt\.ecr}) do
        CrystalLLM::Prompt.render("bare_fallback/instructions")
      end
    end

    it "resolves a bare name from the prompt root for a top-level prompt" do
      CrystalLLM::Prompt.render("top_tone").should eq("Root tone.")
    end

    it "resolves a path name from the prompt roots, not the current prompt directory" do
      CrystalLLM::Prompt.render("work_assistant/safety").should eq("Root safety.")
    end

    it "renders a partial with the hash form" do
      CrystalLLM::Prompt.render("work_assistant/hash_form", name: "Ada").should eq("Be kind to Ada.")
    end

    it "renders a partial with the hash form and no locals" do
      CrystalLLM::Prompt.render("rules").should eq("Stay safe.")
    end

    it "exposes local_assigns in a partial" do
      CrystalLLM::Prompt.render("assigns_partial").should eq("friend Ada")
    end

    it "exposes local_assigns in a prompt" do
      CrystalLLM::Prompt.render("assigns_prompt").should eq("friend")
      CrystalLLM::Prompt.render("assigns_prompt", name: "Ada").should eq("Ada")
    end

    it "keeps a local with an invalid variable name in local_assigns only" do
      CrystalLLM::Prompt.render("invalid_names", "x-y": 1, Name: 2).should eq("12")
    end

    it "keeps a local that starts with a non-ASCII capital in local_assigns only" do
      CrystalLLM::Prompt.render("capital_names", "Élan": 1, "ǅana": 2).should eq("12")
    end

    it "renders Unicode and underscore-prefixed locals" do
      CrystalLLM::Prompt.render("unicode_locals", café: "Coffee", _name2: "Ada").should eq("Coffee Ada")
    end

    it "renders partials with dots in their names and directories" do
      CrystalLLM::Prompt.render("dotted", name: "Ada").should eq("Dear Ada")
    end

    it "treats nil locals in the hash form as no locals" do
      CrystalLLM::Prompt.render("nil_locals").should eq("Stay calm.")
    end

    it "renders nested partials" do
      CrystalLLM::Prompt.render("nested").should eq("outer inner")
    end

    it "resolves a bare name next to the partial that renders it" do
      CrystalLLM::Prompt.render("nested_shared").should eq("outer inner")
    end

    it "raises PromptNotFoundError for a missing partial" do
      expect_raises(CrystalLLM::PromptNotFoundError, %r{work_assistant/_absent\.txt\.ecr}) do
        CrystalLLM::Prompt.render("work_assistant/missing_partial")
      end
    end

    it "reports the root path for a missing path partial" do
      expect_raises(CrystalLLM::PromptNotFoundError, %r{prompts/shared/_absent\.txt\.ecr}) do
        CrystalLLM::Prompt.render("work_assistant/missing_path")
      end
    end
  end

  describe ".roots" do
    it "keeps the application root first" do
      CrystalLLM::Prompt.roots.first.should eq(CrystalLLM::Prompt.root)
      CrystalLLM::Prompt.roots.to_a.should eq(["app/prompts", "spec/fixtures/prompts/app",
                                               "spec/fixtures/prompts/engine", "spec/fixtures/prompts/absent"])
    end

    it "yields the roots in lookup order and appends with Roots.<< and Roots.push" do
      roots = [] of String
      CrystalLLM::Prompt.roots.each { |root| roots << root }
      roots.should eq(CrystalLLM::Prompt.roots.to_a)
      CrystalLLM::Prompt.roots.should be_a(CrystalLLM::Prompt::Roots)
      CrystalLLM::Prompt.roots.should be(CrystalLLM::Prompt.roots)
      CrystalLLM::Prompt.roots.inspect.should eq(roots.inspect)
      CrystalLLM::Prompt.path("engine_agent/instructions")
        .should eq("spec/fixtures/prompts/engine/engine_agent/instructions.txt.ecr")
    end

    it "resolves a prompt from an engine root when the application does not ship it" do
      CrystalLLM::Prompt.render("engine_agent/instructions", name: "Ava").should eq("Engine prompt for Ava.")
    end

    it "prefers the application prompt over an engine prompt at the same path" do
      CrystalLLM::Prompt.render("engine_agent/override").should eq("Application override.")
    end

    it "resolves the path to the engine file when only the engine ships it" do
      CrystalLLM::Prompt.path("engine_agent/instructions")
        .should eq("spec/fixtures/prompts/engine/engine_agent/instructions.txt.ecr")
    end

    it "renders a partial shipped by an engine" do
      CrystalLLM::Prompt.render("engine_agent/tone").should eq("Engine tone.")
    end

    it "falls back to the application path when no root has the file" do
      CrystalLLM::Prompt.path("missing").should eq("app/prompts/missing.txt.ecr")
      expect_raises(CrystalLLM::PromptNotFoundError, /missing\.txt\.ecr/) { CrystalLLM::Prompt.render("missing") }
    end
  end

  describe "whitespace" do
    it "keeps line breaks without trimming markers" do
      CrystalLLM::Prompt.render("plain_plan", name: "Ada").should eq("\nHi Ada.\n\nBye.")
    end

    it "removes the line break after a tag ending in -%>" do
      CrystalLLM.render_prompt("plan", name: "Ada").should eq("Hi Ada.\nBye.")
      CrystalLLM.render_prompt("plan", name: nil).should eq("Bye.")
    end

    it "trims the partials a prompt renders" do
      CrystalLLM.render_prompt("letter", name: "Ada").should eq("Formal.\nDear Ada.")
    end
  end

  describe "CrystalLLM.render_prompt" do
    it "renders a prompt with locals through the top-level entrypoint" do
      CrystalLLM.render_prompt("friend", name: "Andrey").should eq("Hello, Andrey!")
    end

    it "renders a nested prompt path" do
      CrystalLLM.render_prompt("work_assistant/instructions", user: "Bob").should eq("You assist Bob.")
    end

    it "raises PromptNotFoundError for missing prompts" do
      expect_raises(CrystalLLM::PromptNotFoundError) { CrystalLLM.render_prompt("nonexistent") }
    end
  end
end
