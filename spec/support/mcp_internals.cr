# Spec-only: the private parts of an MCP that upstream's specs reach with
# `send`, and the two methods they stub.
class CrystalLLM::MCP
  def spec_client : CrystalLLM::MCP::Client
    client
  end

  def spec_oauth : CrystalLLM::MCP::OAuth
    oauth_client
  end

  def spec_listener : CrystalLLM::MCP::Listener
    listener
  end

  def spec_http : CrystalLLM::MCP::HTTP
    client.spec_http
  end
end

class CrystalLLM::MCP::Client
  # What `listen` does instead of subscribing, and how often it was called.
  property spec_listen : Proc(CrystalLLM::MCP::Transport::Message, Proc(CrystalLLM::MCP::Transport::Message, Nil), Nil)?
  getter spec_listens = 0

  def spec_http : CrystalLLM::MCP::HTTP
    http.not_nil!
  end

  def spec_reconnect(expired : CrystalLLM::MCP::Transport::Session, options : CrystalLLM::MCP::HTTP::Options?) : Nil
    reconnect(expired, options)
  end

  def listen(changes : CrystalLLM::MCP::Transport::Message,
             options : CrystalLLM::MCP::HTTP::Options? = request_options,
             &block : CrystalLLM::MCP::Transport::Message ->) : CrystalLLM::MCP::Transport::Message?
    @spec_listens += 1
    if stub = @spec_listen
      stub.call(changes, block)
      return
    end

    previous_def(changes, options, &block)
  end
end

class CrystalLLM::MCP::Listener
  # What a listener does instead of waiting before it listens again.
  property spec_pause : Proc(Exception?, Nil)?

  private def pause(seconds : Float64, ending : Exception?) : Nil
    if stub = @spec_pause
      stub.call(ending)
    else
      previous_def(seconds, ending)
    end
  end
end
