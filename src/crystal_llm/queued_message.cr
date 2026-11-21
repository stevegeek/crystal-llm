# ported from lib/ruby_llm/queued_message.rb @ ruby_llm 2.2.3
require "uuid"

module CrystalLLM
  # A user message waiting to join a conversation, from `Chat#queue`. The
  # conversation loop takes it between two of its moves, where it becomes an
  # ordinary user Message.
  #
  #     queued = chat.queue "Use the EU file instead"
  #     chat.queued_messages # => [#<CrystalLLM::QueuedMessage ...>]
  #     queued.withdraw      # => true
  #
  # Divergences from ruby_llm:
  # - The queue a message sits in is a `QueuedMessage::Queue` (ruby_llm
  #   duck-types it).
  # - `sender` is a String or a record of your application that includes
  #   `Accounting::Usage::Owner` (ruby_llm takes any object).
  # - `attachments` holds built Attachment objects: what `with:` was given is
  #   wrapped when the message is queued (ruby_llm keeps it as given and
  #   wraps it when the message joins the conversation).
  class QueuedMessage
    include Support::Inspectable

    # What holds queued messages: `delete` takes *message* out and returns
    # it, or returns nil when it is no longer queued.
    module Queue
      abstract def delete(message : QueuedMessage) : QueuedMessage?
    end

    # Whoever queued a message.
    alias Sender = Accounting::Usage::Owner | String

    # A String that identifies this message among the chat's queued ones.
    getter id : String

    # The text of the message, as given to `Chat#queue`.
    getter content : String?

    # The attachments given with `with:`, or nil.
    getter attachments : Array(Attachment)?

    # Whoever queued the message, as given with `sender:`, or nil. CrystalLLM
    # stores it and hands it back without interpreting it.
    getter sender : Sender?

    # The Time the message was queued.
    getter queued_at : Time

    @queue : Queue?

    # :nodoc:
    def initialize(*, content : String?, attachments = nil, steer : Bool = true, sender : Sender? = nil,
                   queue : Queue? = nil)
      @id = UUID.random.to_s
      @content = content
      @attachments = attachments.nil? ? nil : Attachment.wrap(attachments)
      @steer = steer
      @sender = sender
      @queue = queue
      @queued_at = Time.local
    end

    # Returns whether the message steers the turn that is running, joining it
    # at the next step, rather than waiting for the turn to end.
    def steer? : Bool
      @steer
    end

    # Takes the message out of the queue of the chat it was queued on, as
    # `Chat#withdraw` does. Returns true, or false when it is no longer
    # queued: the loop took it into the conversation, or it was withdrawn
    # already.
    #
    #     queued.withdraw # => true
    def withdraw : Bool
      !@queue.try(&.delete(self)).nil?
    end

    # Returns a copy of the message that a copied chat's *queue* holds, so
    # `#withdraw` takes it out of that chat's queue.
    #
    # :nodoc:
    def requeue(queue : Queue?) : QueuedMessage
      copy = dup
      copy.queue = queue
      copy
    end

    protected def queue=(@queue : Queue?)
    end

    private def inspect_attributes
      {id: id, content: content, steer: steer?}
    end
  end
end
