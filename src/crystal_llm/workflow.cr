# ported from lib/ruby_llm/workflow.rb @ ruby_llm 2.3.0
require "uuid"

module CrystalLLM
  # Adds workflow and step context to CrystalLLM instrumentation and usage
  # records while leaving orchestration in ordinary Crystal code.
  #
  # Create workflows through `CrystalLLM.workflow` rather than constructing
  # this class directly:
  #
  #     CrystalLLM.workflow("Write article", id: "article-42") do |workflow|
  #       notes = workflow.step("Research") { researcher.ask(topic).content }
  #       workflow.step("Draft") { writer.ask(notes).content }
  #     end
  #
  # Divergences from ruby_llm: the workflow context is a
  # `Support::Instrumentation::Payload` with String keys ("workflow_id",
  # "workflow_name", "workflow_metadata", "workflow_step_id", ...), metadata
  # is kept as JSON, and a missing block does not compile.
  class Workflow
    # Returns the workflow identifier shared by its instrumentation events.
    getter id : String

    # Returns the workflow name.
    getter name : String

    @metadata : JSON::Any?
    @config : Configuration
    @workflow_context : Support::Instrumentation::Payload?

    # :nodoc:
    def initialize(name, *, id = nil, metadata = nil, config : Configuration? = nil)
      @name = normalize(name, "name")
      @id = normalize(id || UUID.random.to_s, "id")
      @metadata = metadata.nil? ? nil : Support::JSONValue.any(metadata)
      @config = config || CrystalLLM.config
    end

    # :nodoc:
    def run(&block : Workflow -> T) : T forall T
      link_parent
      workflow = self
      Support::Instrumentation.with_workflow(workflow_context) do
        CrystalLLM.instrument("workflow.crystal_llm", config: @config) { |_event| block.call(workflow) }
      end
    end

    # Runs a named section of Crystal code and adds its identity to every
    # CrystalLLM event emitted by the block. An ID is generated when one is
    # not supplied. Steps can contain regular control flow and may be nested.
    # Returns the block's result.
    def step(name, *, id = nil, &block : -> T) : T forall T
      step_context = workflow_context.dup
      step_context["workflow_step_id"] = normalize(id || UUID.random.to_s, "step id")
      step_context["workflow_step_name"] = normalize(name, "step name")
      parent_id = current_step_id
      step_context["workflow_step_parent_id"] = parent_id if parent_id

      Support::Instrumentation.with_workflow(step_context) do
        CrystalLLM.instrument("workflow_step.crystal_llm", config: @config) { |_event| block.call }
      end
    end

    private def workflow_context : Support::Instrumentation::Payload
      @workflow_context ||= begin
        context = Support::Instrumentation::Payload.new
        context["workflow_id"] = id
        context["workflow_name"] = name
        @metadata.try { |metadata| context["workflow_metadata"] = metadata }
        context
      end
    end

    private def link_parent : Nil
      current = Support::Instrumentation.current_workflow
      context = workflow_context.dup
      context.delete("workflow_parent_id")
      context.delete("workflow_parent_step_id")
      if current && current["workflow_id"]? != id
        context["workflow_parent_id"] = current["workflow_id"]?
        current["workflow_step_id"]?.try { |step_id| context["workflow_parent_step_id"] = step_id }
      end
      @workflow_context = context
    end

    private def current_step_id : String?
      current = Support::Instrumentation.current_workflow
      return unless current && current["workflow_id"]? == id

      current["workflow_step_id"]?.as?(String)
    end

    private def normalize(value, attribute : String) : String
      value = value.to_s
      raise ArgumentError.new("workflow #{attribute} cannot be empty") if value.empty?

      value
    end
  end
end
