# ported from lib/ruby_llm/test_helper/script.rb @ ruby_llm 2.3.0
require "./request"

module CrystalLLM
  module TestHelper
    # The scripted results, the requests made, and the stray-request guard,
    # shared across fibers and threads because a spec's server and the work
    # it starts run in fibers of their own.
    #
    # :nodoc:
    module Script
      # The answer a judgment stub gives a question: a probability, the name
      # of an option, or the index of a level.
      alias Answer = Float64 | Int32 | String | Nil

      # A scripted result, as each stub gives it.
      alias Result = String | ToolCall | Exception | Bool | Array(String) | Array(Float64) |
                     Array(Array(Float64)) | Attachment::Source | Array(Attachment::Source) | Hash(String, Answer)

      # What every reply of a script reports: its *cost* in dollars, and the
      # *interval* between streamed words.
      record Settings, cost : Float64? = nil, interval : Time::Span? = nil

      @@lock = Mutex.new
      @@stubs = {} of String => {Array(Result), Settings}
      @@requests = [] of Request
      @@jobs = {} of String => VideoJob | ResearchJob
      @@strays_prevented = false
      @@recording = false

      def self.stub(operation : String, results : Array(Result), settings : Settings = Settings.new) : Nil
        @@lock.synchronize do
          @@stubs[operation] = {results, settings}
          @@recording = true
        end
      end

      def self.prevent_strays : Nil
        @@lock.synchronize { @@strays_prevented = @@recording = true }
      end

      # Requests are kept only during a test that includes the helper, so a
      # suite's other tests don't pile them up.
      def self.record_requests : Nil
        @@lock.synchronize { @@recording = true }
      end

      def self.strays_prevented? : Bool
        @@lock.synchronize { @@strays_prevented }
      end

      def self.clear : Nil
        @@lock.synchronize do
          @@stubs = {} of String => {Array(Result), Settings}
          @@requests = [] of Request
          @@jobs = {} of String => VideoJob | ResearchJob
          @@strays_prevented = false
          @@recording = false
        end
      end

      def self.active? : Bool
        @@lock.synchronize { !@@stubs.empty? || @@strays_prevented }
      end

      # The next result for *operation* and its settings, or nil when it
      # isn't stubbed. The last result repeats, so a test that doesn't count
      # requests only names one.
      def self.next_result(operation : String) : {Result, Settings}?
        @@lock.synchronize do
          @@stubs[operation]?.try do |(results, settings)|
            {results.size > 1 ? results.shift : results.first, settings}
          end
        end
      end

      def self.record(request : Request) : Nil
        @@lock.synchronize { @@requests << request if @@recording }
      end

      def self.requests : Array(Request)
        @@lock.synchronize { @@requests.dup }
      end

      def self.remember(job : T) : T forall T
        @@lock.synchronize { @@jobs[job.id] = job }
        job
      end

      def self.job(id : String) : VideoJob | ResearchJob | Nil
        @@lock.synchronize { @@jobs[id]? }
      end
    end
  end
end
