# ported from spec/ruby_llm/providers/zai_operations_spec.rb @ ruby_llm 2.2.3
#
# Not ported:
# - "sends only the fields the tokenizer accepts": covered by spec/providers/zai_spec.cr
#   ("counts the messages and tools through the tokenizer").
# - "counts instructions, tools and images before generation": live-only.
# - "turns zero-based pages into a one-based range": covered by spec/providers/zai_spec.cr
#   ("parses the pages of a range", "reads the markdown of a whole document").
# - "counts up from the first page of the range": covered by spec/providers/zai_spec.cr
#   ("parses the pages of a range").
# - "renders cropped images as Markdown images": covered by spec/providers/zai_spec.cr
#   ("parses the pages of a range").
# - "falls back to the whole markdown when no layout comes back": covered by spec/providers/zai_spec.cr
#   ("reads the markdown of a whole document when no layout comes back").
# - "reads each page of a PDF": live-only.
# - "takes at most a first and a last frame", "leaves a remote frame to Z.ai", "refuses anything but images":
#   covered by spec/providers/zai_spec.cr ("takes at most two image frames, inline or by URL, before sending",
#   "submits a job, polls the async result, and returns the hosted video").
# - "needs a job id back", "follows the job through its states", "says so when a finished job has no video":
#   covered by spec/providers/zai_spec.cr ("reports a failed job and a job with no video").
# - "generates a video and points at the hosted file": live-only.
require "../spec_helper"
require "../support/compatible_providers"

private PDF = CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "sample.pdf"])

private def protocol : CrystalLLM::Providers::ZAI::ChatCompletions
  provider = CrystalLLM::Providers::ZAI.new(CompatSpec.config { |config| config.zai_api_key = "test" })
  CrystalLLM::Providers::ZAI::ChatCompletions.new(provider, CompatSpec.model("glm-5.3-flash", "zai"))
end

private def finished : JSON::Any
  JSON.parse(%({"model": "CogVideoX-3", "task_status": "SUCCESS",
                "video_result": [{"url": "https://cdn.example.com/a.mp4"}]}))
end

describe CrystalLLM::Providers::ZAI do
  describe "token counting" do
    it "includes image tokens in the count" do
      body = {usage: {prompt_tokens: 16, image_tokens: 640, total_tokens: 656}}

      protocol.parse_count_tokens_response(CompatSpec.response(body)).should eq(656)
    end
  end

  describe "OCR" do
    it "refuses pages that are not one continuous range" do
      [[0, 2], [] of Int32, [1, 1]].each do |pages|
        expect_raises(ArgumentError, /continuous/) do
          protocol.render_ocr_payload(PDF, model: "glm-ocr", pages: pages)
        end
      end
    end

    it "numbers each page from the range it asked for" do
      zai = protocol
      zai.render_ocr_payload(PDF, model: "glm-ocr", pages: [3])
      body = JSON.parse(%({"model": "GLM-OCR", "md_results": "# Title",
        "layout_details": [[
          {"index": 0, "label": "text", "content": "# Title"},
          {"index": 1, "label": "image"},
          {"index": 2, "label": "table", "content": "<table></table>"}
        ]],
        "usage": {"total_tokens": 9}}))

      ocr = zai.parse_ocr_response(CompatSpec.response(body), model: "glm-ocr")

      ocr.model.should eq("glm-ocr")
      ocr.usage.should eq(JSON.parse(%({"total_tokens": 9})))
      ocr.pages.first.index.should eq(3)
      ocr.pages.first.markdown.should eq("# Title\n\n<table></table>")
      ocr.pages.first.tables.not_nil!.as_a.map(&.["content"]).should eq(["<table></table>"])
      ocr.pages.first.images.not_nil!.as_a.map(&.["label"]).should eq(["image"])
    end

    it "numbers pages from a range set through provider options" do
      zai = protocol
      zai.render_ocr_payload(PDF, model: "glm-ocr",
        provider_options: json_hash(%({"start_page_id": 3, "end_page_id": 4})))
      body = JSON.parse(%({"layout_details": [[{"content": "one"}], [{"content": "two"}]]}))

      zai.parse_ocr_response(CompatSpec.response(body), model: "glm-ocr").pages.map(&.index).should eq([2, 3])
    end
  end

  describe "video generation" do
    it "sends reference images as a list and keeps provider options" do
      zai = protocol
      payload = zai.render_video_payload("Move", model: "cogvideox-3", with: [CompatSpec.image, CompatSpec.image],
        provider_options: json_hash(%({"quality": "speed", "duration": 5, "size": "1280x720"})))

      payload["model"].should eq("cogvideox-3")
      payload["prompt"].should eq("Move")
      payload["quality"].should eq("speed")
      payload["image_url"].as_a.size.should eq(2)
      payload["image_url"].as_a.each(&.as_s.should(start_with("data:image/png;base64,")))
      zai.video_request_settings(payload).should eq(json_hash(%({"duration": 5, "resolution": "1280x720"})))
    end

    it "leaves the prompt out of an image-only request" do
      protocol.render_video_payload(nil, model: "cogvideox-3", with: [CompatSpec.image])
        .has_key?("prompt").should be_false
    end

    it "points the finished video at its hosted URL" do
      zai = protocol
      job = CrystalLLM::VideoJob.new(id: "task-1", protocol: zai, model: "cogvideox-3", raw: finished)

      video = zai.download_video(job)

      video.url.should eq("https://cdn.example.com/a.mp4")
      video.mime_type.should eq("video/mp4")
      video.data.should be_nil
      video.model.should eq("CogVideoX-3")
    end
  end
end
