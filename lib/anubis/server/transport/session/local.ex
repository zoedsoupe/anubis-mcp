defmodule Anubis.Server.Transport.Session.Local do
  @moduledoc """
  Default session dispatcher for single-node deployments.

  Delivers messages straight to the session process with `GenServer.call/3`
  and `GenServer.cast/2`, using the wire shapes documented in
  `Anubis.Server.Transport.Session`. Streaming POSTs use a dedicated, single-use
  dispatcher process. Its mailbox is reserved for progress and the asynchronous
  session reply.
  """

  @behaviour Anubis.Server.Transport.Session

  alias Anubis.Server.Transport.Session

  @default_timeout 5000

  @impl Session
  def dispatch_request(session, message, %{response_stream: stream} = context, opts) when is_reference(stream) do
    # The POST starts a dedicated dispatcher. Relay progress through it so the
    # session emits both progress and the reply to one process, in order.
    relay = :erlang.alias()
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    # Queue the timeout alongside progress so a busy stream cannot starve it.
    timer = if timeout != :infinity, do: Process.send_after(self(), {:dispatch_timeout, relay}, timeout)

    try do
      request = :gen_server.send_request(session, {:mcp_request, message, %{context | response_stream: relay}})
      await_reply(request, relay, stream)
    after
      if timer, do: Process.cancel_timer(timer)
      :erlang.unalias(relay)
    end
  end

  def dispatch_request(session, message, context, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(session, {:mcp_request, message, context}, timeout)
  end

  defp await_reply(request, relay, stream) do
    receive do
      {:dispatch_timeout, ^relay} ->
        :gen_server.receive_response(request, 0)
        exit(:timeout)

      {:request_progress, ^relay, notification} ->
        send(stream, {:request_progress, stream, notification})
        await_reply(request, relay, stream)

      message ->
        case :gen_server.check_response(message, request) do
          {:reply, reply} -> reply
          {:error, {reason, _server}} -> exit(reason)
          :no_reply -> await_reply(request, relay, stream)
        end
    end
  end

  @impl Session
  def dispatch_notification(session, message, context) do
    GenServer.cast(session, {:mcp_notification, message, context})
  end

  @impl Session
  def dispatch_response(session, message, context) do
    GenServer.cast(session, {:mcp_response, message, context})
  end
end
