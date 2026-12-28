defmodule Anubis.Server.Transport.StreamableHTTP.RequestDispatch do
  @moduledoc false

  # Dispatches a Streamable HTTP request and, when the synchronous wait
  # times out, asks the session to cancel exactly that JSON-RPC request
  # through the same `notifications/cancelled` path clients use.
  #
  # The cancel is sent from the process that dispatched the request. The
  # session therefore sees the request before the cancellation, even when the
  # request was still queued when the timeout fired.

  alias Anubis.Server.Transport.Session

  @timeout_reason "request timeout"

  @spec dispatch(Session.session(), Session.message(), Session.context(), keyword()) :: Session.request_reply()
  def dispatch(session, message, context, opts) do
    Session.dispatch_request(session, message, context, opts)
  catch
    :exit, reason ->
      cancel_if_timeout(session, message, context, reason)
      exit(reason)
  end

  @doc false
  @spec cancel_if_timeout(Session.session(), Session.message(), Session.context(), term()) :: :ok
  def cancel_if_timeout(session, message, context, reason) do
    if timeout_exit?(reason), do: cancel(session, message, context), else: :ok
  end

  # `GenServer.call/3` exits with the wrapped call tuple; the streamed
  # dispatcher exits with the bare reason.
  defp timeout_exit?(:timeout), do: true
  defp timeout_exit?({:timeout, {GenServer, :call, _call}}), do: true
  defp timeout_exit?(_reason), do: false

  defp cancel(session, %{"id" => request_id}, context) when is_binary(request_id) or is_integer(request_id) do
    notification = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => request_id, "reason" => @timeout_reason}
    }

    # The POST stream alias belongs to the request being abandoned; the
    # session has no use for it while processing the cancellation.
    Session.dispatch_notification(session, notification, Map.delete(context || %{}, :response_stream))
  end

  defp cancel(_session, _message, _context), do: :ok
end
