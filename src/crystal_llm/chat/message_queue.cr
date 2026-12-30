# ported from lib/ruby_llm/chat/message_queue.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # What holds a chat's queued messages. `MessageQueue` keeps them in
    # memory; a persistence integration swaps in a subclass of its own
    # (`Chat#message_queue=`) that keeps them in records. ruby_llm duck-types
    # it.
    #
    # :nodoc:
    abstract class Queue
      include QueuedMessage::Queue

      abstract def push(*, content : String?, attachments, steer : Bool, sender : QueuedMessage::Sender?) : QueuedMessage

      # Takes the message, or the one with the id, out of the queue and
      # returns it, or nil when it is no longer queued.
      abstract def delete(message : QueuedMessage | String) : QueuedMessage?

      abstract def to_a : Array(QueuedMessage)

      # Whether no message waits, or none that steers with *steering_only*.
      abstract def none?(*, steering_only : Bool = false) : Bool

      # Takes every message, or with *steering_only* those that steer, adds
      # each to the conversation, and yields the Message it became (nil when
      # a callback withdrew it) and the QueuedMessage.
      abstract def take(*, steering_only : Bool = false, & : Message?, QueuedMessage ->) : Nil
    end

    # Holds a chat's queued messages in memory. Any fiber may queue or
    # withdraw while the conversation loop takes them, and each message is
    # taken or withdrawn once. A message that fails to join stays queued,
    # with the ones taken after it, and those that joined are already
    # yielded.
    #
    # Divergence: ruby_llm also guards the moment a message joins against a
    # Timeout that interrupts it. Nothing interrupts a Crystal fiber there.
    #
    # :nodoc:
    class MessageQueue < Queue
      @messages : Array(QueuedMessage)
      @lock = Mutex.new

      def initialize(messages : Array(QueuedMessage) = [] of QueuedMessage, &add : QueuedMessage -> Message?)
        @add = add
        @messages = [] of QueuedMessage
        messages.each { |message| @messages << message.requeue(self) }
      end

      def push(*, content : String?, attachments, steer : Bool, sender : QueuedMessage::Sender?) : QueuedMessage
        queued = QueuedMessage.new(content: content, attachments: attachments, steer: steer, sender: sender,
          queue: self)
        @lock.synchronize { @messages << queued }
        queued
      end

      def delete(message : QueuedMessage | String) : QueuedMessage?
        id = message.is_a?(QueuedMessage) ? message.id : message
        @lock.synchronize do
          index = @messages.index { |queued| queued.id == id }
          index ? @messages.delete_at(index) : nil
        end
      end

      def to_a : Array(QueuedMessage)
        @lock.synchronize { @messages.dup }
      end

      def none?(*, steering_only : Bool = false) : Bool
        @lock.synchronize { @messages.none? { |message| message.steer? || !steering_only } }
      end

      def take(*, steering_only : Bool = false, & : Message?, QueuedMessage ->) : Nil
        taken = @lock.synchronize do
          ready, @messages = @messages.partition { |message| message.steer? || !steering_only }
          ready
        end
        begin
          while queued = taken.first?
            message = @add.call(queued)
            taken.shift
            yield message, queued
          end
        ensure
          @lock.synchronize { @messages = taken + @messages } unless taken.empty?
        end
      end
    end
  end
end
