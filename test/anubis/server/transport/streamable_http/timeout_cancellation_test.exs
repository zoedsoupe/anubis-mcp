defmodule Anubis.Server.Transport.StreamableHTTP.TimeoutCancellationTest do
  use Anubis.MCP.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Anubis.Server.Registry
  alias Anubis.Server.Supervisor, as: ServerSupervisor
  alias Anubis.Server.Transport.StreamableHTTP
  alias Anubis.Server.Transport.StreamableHTTP.Plug, as: StreamableHTTPPlug
  alias Anubis.Server.Transport.StreamableHTTP.RequestDispatch
  alias Anubis.Test.SyncHelpers

  @server AsyncDispatchTestServer
  @session_id "timeout-cancellation-session"
  # Short enough to keep the suite fast, long enough for the request to reach
  # the session before the caller gives up.
  @fast_timeout 500

  setup do
    task_sup = Registry.task_supervisor_name(@server)
    start_supervised!({Task.Supervisor, name: task_sup})

    transport_name = Registry.transport_name(@server, StubTransport)
    start_supervised!({StubTransport, name: transport_name})

    registry_name = Registry.registry_name(@server)
    start_supervised!({Registry.Local, name: registry_name})

    session_sup_name = Registry.session_supervisor_name(@server)
    start_supervised!({DynamicSupervisor, name: session_sup_name, strategy: :one_for_one})

    http_transport = Registry.transport_name(@server, :streamable_http)

    start_supervised!(
      {StreamableHTTP, server: @server, name: http_transport, task_supervisor: task_sup, keepalive: false}
    )

    :persistent_term.put({ServerSupervisor, @server, :session_config}, %{
      server_module: @server,
      registry_mod: Registry.Local,
      transport: [layer: StubTransport, name: transport_name],
      session_idle_timeout: nil,
      timeout: 30_000,
      task_supervisor: task_sup
    })

    on_exit(fn -> :persistent_term.erase({ServerSupervisor, @server, :session_config}) end)

    session_name = Registry.session_name(@server, @session_id)

    {:ok, session} =
      ServerSupervisor.start_session(@server,
        session_id: @session_id,
        server_module: @server,
        name: session_name,
        transport: [layer: StubTransport, name: transport_name],
        session_idle_timeout: 1_800_000,
        timeout: 30_000,
        task_supervisor: task_sup
      )

    :ok = Registry.Local.register_session(registry_name, @session_id, session)

    ctx = %{assigns: %{test_pid: self()}}
    init = build_request("initialize", init_params(), "init")
    {:ok, _} = GenServer.call(session, {:mcp_request, init, ctx})
    :ok = GenServer.cast(session, {:mcp_notification, build_notification("notifications/initialized"), ctx})
    SyncHelpers.await_state(session, & &1.initialized)

    %{
      session: session,
      opts: StreamableHTTPPlug.init(server: @server, request_timeout: 5_000),
      fast_opts: StreamableHTTPPlug.init(server: @server, request_timeout: @fast_timeout)
    }
  end

  describe "JSON response mode" do
    test "a timed-out running request stops its tool and a queued request still completes", %{
      session: session,
      opts: opts,
      fast_opts: fast_opts
    } do
      test_pid = self()

      victim =
        Task.async(fn ->
          post(
            fast_opts,
            "tools/call",
            tool("wait_signal", "victim"),
            "victim-running",
            "application/json",
            test_pid
          )
        end)

      assert_receive {:tool_running, victim_pid, :victim}, 1_000
      victim_ref = Process.monitor(victim_pid)

      survivor =
        Task.async(fn ->
          post(
            opts,
            "tools/call",
            tool("wait_signal", "survivor"),
            "survivor-running",
            "application/json",
            test_pid
          )
        end)

      conn = Task.await(victim, 1_000)
      assert conn.status == 400
      assert error_code(conn) == -32_603

      assert_receive {:DOWN, ^victim_ref, :process, ^victim_pid, _reason}, 1_000

      assert_receive {:tool_running, survivor_pid, :survivor}, 1_000
      send(survivor_pid, {:proceed, :survivor})

      survivor_conn = Task.await(survivor, 1_000)
      assert survivor_conn.status == 200
      assert tool_text(survivor_conn) == "done survivor"
      assert Process.alive?(session)
    end

    test "a timed-out queued request is cancelled and never starts", %{
      session: session,
      opts: opts,
      fast_opts: fast_opts
    } do
      test_pid = self()

      blocker =
        Task.async(fn ->
          post(opts, "tools/call", tool("wait_signal", "blocker"), "blocker", "application/json", test_pid)
        end)

      assert_receive {:tool_running, blocker_pid, :blocker}, 1_000

      survivor =
        Task.async(fn ->
          post(
            opts,
            "tools/call",
            tool("wait_signal", "survivor"),
            "survivor-queued",
            "application/json",
            test_pid
          )
        end)

      SyncHelpers.await_state(session, fn state ->
        queued_ids(state) == ["survivor-queued"]
      end)

      conn =
        post(
          fast_opts,
          "tools/call",
          tool("wait_signal", "victim"),
          "victim-queued",
          "application/json",
          test_pid
        )

      assert conn.status == 400
      assert error_code(conn) == -32_603

      SyncHelpers.await_state(session, fn state -> queued_ids(state) == ["survivor-queued"] end)

      send(blocker_pid, {:proceed, :blocker})
      assert Task.await(blocker, 1_000).status == 200

      assert_receive {:tool_running, survivor_pid, :survivor}, 1_000
      send(survivor_pid, {:proceed, :survivor})
      assert Task.await(survivor, 1_000).status == 200

      refute_received {:tool_running, _pid, :victim}
      assert Process.alive?(session)
    end
  end

  describe "SSE response mode" do
    test "a timed-out streamed tool POST stops the running tool", %{fast_opts: fast_opts} do
      conn =
        post(
          fast_opts,
          "tools/call",
          tool("wait_signal", "sse-victim"),
          "sse-victim",
          "application/json, text/event-stream",
          self()
        )

      assert conn.status == 400
      assert error_code(conn) == -32_603

      assert_receive {:tool_running, tool_pid, :"sse-victim"}, 1_000
      tool_ref = Process.monitor(tool_pid)
      assert_receive {:DOWN, ^tool_ref, :process, ^tool_pid, _reason}, 1_000
    end
  end

  describe "RequestDispatch" do
    test "cancels the request on both timeout exit shapes and drops the response stream alias" do
      session = start_fake_session()
      stream = make_ref()
      message = request_message("timed-out")
      context = %{response_stream: stream, assigns: %{}}

      assert :ok = RequestDispatch.cancel_if_timeout(session, message, context, :timeout)
      assert_cancelled("timed-out", received_cancellation(context))

      assert :ok =
               RequestDispatch.cancel_if_timeout(
                 session,
                 request_message("call-timeout"),
                 context,
                 {:timeout, {GenServer, :call, [session, :request, 5000]}}
               )

      assert_cancelled("call-timeout", received_cancellation(context))
    end

    test "does not cancel on unrelated exits" do
      session = start_fake_session()
      message = request_message("unrelated")

      assert :ok =
               RequestDispatch.cancel_if_timeout(
                 session,
                 message,
                 %{},
                 {:noproc, {GenServer, :call, [session, :request, 5000]}}
               )

      assert :ok = RequestDispatch.cancel_if_timeout(session, message, %{}, :normal)
      assert :ok = RequestDispatch.cancel_if_timeout(session, message, %{}, {:shutdown, :timeout})
      refute_receive {:fake_session, {:notification, _, _}}, 100
    end

    test "dispatch re-exits unrelated failures without cancelling" do
      parent = self()

      session =
        spawn(fn ->
          receive do
            {:"$gen_call", _from, _request} ->
              exit(:boom)

            {:"$gen_cast", {:mcp_notification, notification, context}} ->
              send(parent, {:notification, notification, context})
          end
        end)

      reason = catch_exit(RequestDispatch.dispatch(session, request_message("boom"), %{}, timeout: 1_000))

      assert {:boom, {GenServer, :call, _}} = reason
      refute_receive {:notification, _, _}, 100
    end
  end

  defp post(opts, method, params, id, accept, test_pid) do
    body = JSON.encode!(build_request(method, params, id))

    :post
    |> conn("/", body)
    |> Map.put(:assigns, %{test_pid: test_pid})
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", accept)
    |> put_req_header("mcp-session-id", @session_id)
    |> StreamableHTTPPlug.call(opts)
  end

  defp tool(name, signal) do
    %{"name" => name, "arguments" => %{"signal" => signal}}
  end

  defp init_params do
    %{
      "protocolVersion" => "2025-03-26",
      "clientInfo" => %{"name" => "TimeoutTest", "version" => "1.0"},
      "capabilities" => %{}
    }
  end

  defp request_message(id) do
    build_request("tools/call", %{"name" => "wait_signal", "arguments" => %{"signal" => "x"}}, id)
  end

  defp queued_ids(state) do
    state.request_queue
    |> :queue.to_list()
    |> Enum.map(fn {%{"id" => id}, _ctx, _from} -> id end)
  end

  defp error_code(conn) do
    {:ok, body} = JSON.decode(conn.resp_body)
    get_in(body, ["error", "code"])
  end

  defp tool_text(conn) do
    {:ok, body} = JSON.decode(conn.resp_body)
    [%{"text" => text}] = get_in(body, ["result", "content"])
    text
  end

  defp start_fake_session do
    parent = self()

    session =
      spawn(fn ->
        fake_session(parent)
      end)

    on_exit(fn ->
      Process.exit(session, :kill)
    end)

    session
  end

  defp fake_session(parent) do
    receive do
      {:"$gen_cast", {:mcp_notification, notification, context}} ->
        send(parent, {:fake_session, {:notification, notification, context}})
    end

    fake_session(parent)
  end

  defp received_cancellation(context) do
    assert_receive {:fake_session, {:notification, notification, cancelled_context}}, 1_000
    assert notification["method"] == "notifications/cancelled"
    assert notification["params"]["reason"] == "request timeout"
    refute Map.has_key?(cancelled_context, :response_stream)
    assert cancelled_context.assigns == context.assigns
    notification
  end

  defp assert_cancelled(request_id, notification) do
    assert notification["params"]["requestId"] == request_id
  end
end
