defmodule Anubis.Server.Transport.SessionTest do
  use Anubis.MCP.Case, async: false

  import ExUnit.CaptureLog

  alias Anubis.Server.Transport.Session, as: SessionDispatcher
  alias Anubis.Server.Transport.Session.Local

  defmodule RecordingDispatcher do
    @moduledoc false

    @behaviour SessionDispatcher

    @impl true
    def dispatch_request(session, message, context, opts) do
      record(context, {:request, message, opts})
      Local.dispatch_request(session, message, context, opts)
    end

    @impl true
    def dispatch_notification(session, message, context) do
      record(context, {:notification, message})
      Local.dispatch_notification(session, message, context)
    end

    @impl true
    def dispatch_response(session, message, context) do
      record(context, {:response, message})
      Local.dispatch_response(session, message, context)
    end

    defp record(%{test_pid: pid}, entry), do: send(pid, {:dispatched, entry})
    defp record(_context, _entry), do: :ok
  end

  describe "Local dispatcher" do
    setup :initialized_server

    test "dispatch_request/4 delivers the request and returns the encoded reply", %{server: session} do
      ping = build_request("ping")

      assert {:ok, reply} = Local.dispatch_request(session, ping, %{}, [])
      assert %{"result" => %{}, "id" => id} = JSON.decode!(reply)
      assert id == ping["id"]
    end

    test "progress and completion reach the POST through the same dispatcher" do
      stream = :erlang.alias()
      session = self()
      message = build_request("tools/call", %{"name" => "slow", "arguments" => %{}})

      task =
        Task.async(fn ->
          result = Local.dispatch_request(session, message, %{response_stream: stream}, timeout: :infinity)
          send(session, {:finished, result})
        end)

      assert_receive {:"$gen_call", from, {:mcp_request, ^message, %{response_stream: relay}}}
      # The session cannot bypass the dispatcher, even on the last progress event.
      refute relay == stream
      send(relay, {:request_progress, relay, "first"})
      assert_receive {:request_progress, ^stream, "first"}
      send(relay, {:request_progress, relay, "last"})
      GenServer.reply(from, {:ok, "done"})
      Task.await(task)
      assert_receive next
      assert next == {:request_progress, stream, "last"}
      assert_receive {:finished, {:ok, "done"}}
      :erlang.unalias(stream)
    end

    test "a streaming dispatch still times out without a reply" do
      session = self()
      stream = :erlang.alias()

      task =
        Task.async(fn ->
          catch_exit(Local.dispatch_request(session, build_request("ping"), %{response_stream: stream}, timeout: 50))
        end)

      assert_receive {:"$gen_call", _, {:mcp_request, _, %{response_stream: relay}}}
      send(relay, {:request_progress, relay, "working"})
      assert Task.await(task) == :timeout
      :erlang.unalias(stream)
    end

    test "dispatch_notification/3 delivers the notification asynchronously", %{server: session} do
      notification = build_notification("notifications/initialized", %{})

      assert :ok = Local.dispatch_notification(session, notification, %{})
    end

    test "dispatch_response/3 delivers the response asynchronously", %{server: session} do
      response = build_response(%{}, "unknown-request-id")

      log =
        capture_log(fn ->
          assert :ok = Local.dispatch_response(session, response, %{})
          :sys.get_state(session)
        end)

      assert log =~ "unexpected_response"
      assert log =~ "unknown-request-id"
    end
  end

  describe "configured dispatcher" do
    setup do
      Application.put_env(:anubis_mcp, :session_dispatcher, RecordingDispatcher)
      on_exit(fn -> Application.delete_env(:anubis_mcp, :session_dispatcher) end)
    end

    setup :initialized_server

    test "delegates every dispatch call to the configured adapter", %{server: session} do
      context = %{test_pid: self()}

      ping = build_request("ping")
      assert {:ok, _} = SessionDispatcher.dispatch_request(session, ping, context)
      assert_received {:dispatched, {:request, ^ping, []}}

      notification = build_notification("notifications/initialized", %{})
      assert :ok = SessionDispatcher.dispatch_notification(session, notification, context)
      assert_received {:dispatched, {:notification, ^notification}}

      response = build_response(%{}, "unknown-request-id")

      log =
        capture_log(fn ->
          assert :ok = SessionDispatcher.dispatch_response(session, response, context)
          assert_received {:dispatched, {:response, ^response}}
          :sys.get_state(session)
        end)

      assert log =~ "unexpected_response"
      assert log =~ "unknown-request-id"
    end
  end

  test "dispatcher defaults to the local adapter" do
    Application.delete_env(:anubis_mcp, :session_dispatcher)

    assert Anubis.get_session_dispatcher() == Local
  end
end
