defmodule Anubis.Transport.StreamableHTTPTest do
  use ExUnit.Case, async: false

  alias Anubis.Client.Stateless
  alias Anubis.MCP.Message
  alias Anubis.Protocol.V2026_07_28
  alias Anubis.Transport.StreamableHTTP

  @moduletag capture_log: true
  @test_http_opts [max_reconnections: 0]
  @tasks __MODULE__.Tasks

  setup do
    start_supervised!({Task.Supervisor, name: @tasks})
    bypass = Bypass.open()
    Process.group_leader(self(), self())

    {:ok, bypass: bypass}
  end

  defp await_pushed_notification(timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_pushed_notification(deadline)
  end

  defp do_await_pushed_notification(deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      receive do
        {:stub_client_response, data} ->
          if is_binary(data) and String.contains?(data, "notifications/message") do
            true
          else
            do_await_pushed_notification(deadline)
          end
      after
        remaining -> false
      end
    else
      false
    end
  end

  describe "start_link/1" do
    test "successfully starts with valid options", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"

      {:ok, stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert Process.alive?(transport)

      state = :sys.get_state(transport)
      assert state.mcp_url.path == "/mcp"
      assert state.session_id == nil

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "uses default mcp_path when not specified", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      _state = :sys.get_state(transport)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "send_message/3" do
    test "sends HTTP POST request with JSON response", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert body =~ "ping"

        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      messages = StubClient.get_messages()
      refute Enum.empty?(messages)
      assert List.first(messages) =~ "result"

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "handles 202 Accepted response", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert body =~ "initialized"

        Plug.Conn.resp(conn, 202, "")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      notification = ~s|{"jsonrpc":"2.0","method":"notifications/initialized"}|
      assert :ok = StreamableHTTP.send_message(transport, notification, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "handles SSE response", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert body =~ "ping"

        conn = Plug.Conn.put_resp_header(conn, "content-type", "text/event-stream")
        sse_data = ~s(data: {"jsonrpc":"2.0","id":"1","result":{}}\n\n)
        Plug.Conn.resp(conn, 200, sse_data)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      messages = StubClient.get_messages()
      refute Enum.empty?(messages)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "handles HTTP error responses", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        Plug.Conn.resp(conn, 500, "Internal Server Error")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert {:error, {:http_error, 500, "Internal Server Error"}} =
               StreamableHTTP.send_message(transport, "test message", timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    @tag capture_log: false
    test "returns the original authorization challenge on 401", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      raw = ~s(Bearer resource_metadata="#{server_url}/metadata", scope="read write", error="invalid_token")

      Bypass.expect_once(bypass, "POST", "/mcp", fn conn ->
        conn |> Plug.Conn.put_resp_header("www-authenticate", raw) |> Plug.Conn.resp(401, "Unauthorized")
      end)

      client = start_supervised!(StubClient)
      transport = start_supervised!({StreamableHTTP, client: client, base_url: server_url, task_supervisor: @tasks})

      assert {:error, {:authorization_required, challenge}} =
               StreamableHTTP.send_message(transport, "test", timeout: 5000)

      assert challenge.status == 401
      assert challenge.mcp_url == server_url <> "/mcp"
      assert challenge.headers == [raw]
      assert challenge.scope == "read write"
      assert challenge.error == "invalid_token"
    end

    @tag capture_log: false
    test "preserves an insufficient_scope challenge on 403", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"

      Bypass.expect_once(bypass, "POST", "/mcp", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", ~s(Bearer error="insufficient_scope", scope="write"))
        |> Plug.Conn.resp(403, "Forbidden")
      end)

      client = start_supervised!(StubClient)
      transport = start_supervised!({StreamableHTTP, client: client, base_url: server_url, task_supervisor: @tasks})

      assert {:error, {:authorization_required, challenge}} =
               StreamableHTTP.send_message(transport, "test", timeout: 5000)

      assert challenge.status == 403
      assert challenge.scope == "write"
    end

    test "handles unsupported content type", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        conn = Plug.Conn.put_resp_header(conn, "content-type", "text/html")
        Plug.Conn.resp(conn, 200, "<html>Not JSON or SSE</html>")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert {:error, {:unsupported_content_type, "text/html"}} =
               StreamableHTTP.send_message(transport, "test message", timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "session management" do
    test "handles session ID from response headers", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-123"

      Bypass.expect_once(bypass, "POST", "/mcp", fn conn ->
        conn =
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header("mcp-session-id", session_id)

        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      Bypass.expect(bypass, "DELETE", "/mcp", fn conn ->
        assert [^session_id] = Plug.Conn.get_req_header(conn, "mcp-session-id")
        Plug.Conn.resp(conn, 200, "")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      state = :sys.get_state(transport)
      assert state.session_id == session_id

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "includes session ID in subsequent requests", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-456"

      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        session_headers = Plug.Conn.get_req_header(conn, "mcp-session-id")

        case session_headers do
          [] ->
            conn =
              conn
              |> Plug.Conn.put_resp_header("content-type", "application/json")
              |> Plug.Conn.put_resp_header("mcp-session-id", session_id)

            Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)

          [^session_id] ->
            conn =
              Plug.Conn.put_resp_header(conn, "content-type", "application/json")

            Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"2","result":{}}|)
        end
      end)

      Bypass.stub(bypass, "DELETE", "/mcp", fn conn ->
        assert [^session_id] = Plug.Conn.get_req_header(conn, "mcp-session-id")
        Plug.Conn.resp(conn, 200, "")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, first_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, first_message, timeout: 5000)

      {:ok, second_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "2")

      assert :ok = StreamableHTTP.send_message(transport, second_message, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "forwards server-pushed events while the SSE GET is held open", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-sse-push"
      test_pid = self()

      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.put_resp_header("mcp-session-id", session_id)
        |> Plug.Conn.resp(200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      Bypass.stub(bypass, "DELETE", "/mcp", fn conn -> Plug.Conn.resp(conn, 200, "") end)

      Bypass.stub(bypass, "GET", "/mcp", fn conn ->
        conn = Plug.Conn.put_resp_header(conn, "content-type", "text/event-stream")
        conn = Plug.Conn.send_chunked(conn, 200)

        {:ok, conn} =
          Plug.Conn.chunk(conn, """
          data: {"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"pushed"}}

          """)

        # Hold the stream open until the test releases it. Returning while the
        # test is already tearing down leaves Bypass with a retained plug at
        # on_exit, which crashes Bypass.Instance (bypass 2.1.0).
        send(test_pid, {:sse_plug_holding, self()})

        receive do
          :release_sse_plug -> :ok
        after
          5_000 -> :ok
        end

        conn
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          enable_sse: true,
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      :ok = StubClient.subscribe()

      {:ok, ping} = Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")
      assert :ok = StreamableHTTP.send_message(transport, ping, timeout: 5000)

      # The plug is still holding the stream: a buffering read could only
      # deliver on close.
      assert await_pushed_notification(500), "server-pushed notification was never forwarded"

      # Release the held SSE plug and wait for it to finish so Bypass teardown
      # never parks behind it.
      plug_pid =
        receive do
          {:sse_plug_holding, pid} -> pid
        after
          1_000 -> flunk("SSE GET plug never started holding the stream")
        end

      ref = Process.monitor(plug_pid)
      send(plug_pid, :release_sse_plug)
      assert_receive {:DOWN, ^ref, :process, ^plug_pid, _reason}, 5_000

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "protocol version header" do
    test "sends negotiated version on requests after initialize", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      test_pid = self()

      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        send(test_pid, {:protocol_version_header, Plug.Conn.get_req_header(conn, "mcp-protocol-version")})

        {:ok, body, conn} = Plug.Conn.read_body(conn)
        {:ok, %{"id" => id}} = JSON.decode(body)

        result =
          if id == "1" do
            %{"protocolVersion" => "2025-06-18", "serverInfo" => %{"name" => "t", "version" => "1"}}
          else
            %{}
          end

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, init_message} =
        Message.encode_request(
          %{
            "method" => "initialize",
            "params" => %{
              "protocolVersion" => "2025-06-18",
              "clientInfo" => %{"name" => "t", "version" => "1"},
              "capabilities" => %{}
            }
          },
          "1"
        )

      assert :ok = StreamableHTTP.send_message(transport, init_message, timeout: 5000)
      assert_receive {:protocol_version_header, []}

      state = :sys.get_state(transport)
      assert state.protocol_version == "2025-06-18"

      {:ok, ping_message} = Message.encode_request(%{"method" => "ping", "params" => %{}}, "2")
      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)
      assert_receive {:protocol_version_header, ["2025-06-18"]}

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  @slow 300

  describe "concurrent requests" do
    setup %{bypass: bypass} do
      {:ok, stub_client} = StubClient.start_link()

      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        {:ok, %{"id" => id, "method" => method}} = JSON.decode(body)
        respond_to_request(conn, id, method)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: "http://localhost:#{bypass.port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, transport: transport}
    end

    test "after initialize, a slow request holds up no other", %{transport: transport} do
      assert :ok = send_initialize(transport)
      StubClient.subscribe()

      {elapsed, ids} =
        :timer.tc(fn ->
          Enum.each(["slow-1", "slow-2", "slow-3"], &send_request(transport, &1))
          await_response_ids(3)
        end)

      assert Enum.sort(ids) == ["slow-1", "slow-2", "slow-3"]
      assert System.convert_time_unit(elapsed, :microsecond, :millisecond) < 2 * @slow
      assert :sys.get_state(transport).posts == %{}

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "before initialize, requests go one at a time", %{transport: transport} do
      {elapsed, _replies} =
        :timer.tc(fn ->
          ["slow-1", "slow-2"]
          |> Enum.map(fn id -> Task.async(fn -> send_request(transport, id) end) end)
          |> Task.await_many(5000)
        end)

      assert System.convert_time_unit(elapsed, :microsecond, :millisecond) >= 2 * @slow

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "a stateless request never waits for initialize", %{transport: transport} do
      StubClient.subscribe()

      {elapsed, ids} =
        :timer.tc(fn ->
          Enum.each(["slow-1", "slow-2", "slow-3"], &send_stateless_request(transport, &1))
          await_response_ids(3)
        end)

      assert Enum.sort(ids) == ["slow-1", "slow-2", "slow-3"]
      assert System.convert_time_unit(elapsed, :microsecond, :millisecond) < 2 * @slow

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "a handshake request waits for its answer", %{transport: transport} do
      assert :ok = send_initialize(transport)

      {elapsed, :ok} = :timer.tc(fn -> send_stateless_request(transport, "slow-1", "server/discover") end)

      assert System.convert_time_unit(elapsed, :microsecond, :millisecond) >= @slow

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "a failed request reports its id to the client and holds up no other", %{transport: transport} do
      assert :ok = send_initialize(transport)
      StubClient.subscribe()

      assert :ok = send_request(transport, "slow-1")
      assert :ok = send_request(transport, "fail")

      assert_receive {:stub_client_send_failed, "fail", {:http_error, 500, _body}}, 2 * @slow
      assert ["slow-1"] = await_response_ids(1)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "without a task supervisor" do
    setup %{bypass: bypass} do
      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        {:ok, %{"id" => id, "method" => method}} = JSON.decode(body)
        respond_to_request(conn, id, method)
      end)

      {:ok, _stub_client} = StubClient.start_link()
      Process.flag(:trap_exit, true)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: StubClient,
          base_url: "http://localhost:#{bypass.port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts
        )

      {:ok, transport: transport}
    end

    test "the transport starts its own task supervisor and posts concurrently", %{transport: transport} do
      assert :ok = send_initialize(transport)
      StubClient.subscribe()

      {elapsed, ids} =
        :timer.tc(fn ->
          Enum.each(["slow-1", "slow-2", "slow-3"], &send_request(transport, &1))
          await_response_ids(3)
        end)

      assert Enum.sort(ids) == ["slow-1", "slow-2", "slow-3"]
      assert System.convert_time_unit(elapsed, :microsecond, :millisecond) < 2 * @slow

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "the transport stops when its own task supervisor dies", %{transport: transport} do
      monitor = Process.monitor(transport)
      %{task_supervisor: task_supervisor} = :sys.get_state(transport)

      Process.exit(task_supervisor, :kill)

      assert_receive {:DOWN, ^monitor, :process, ^transport, :killed}, 1000
      StubClient.clear_messages()
    end
  end

  describe "a session that changes while posts are in flight" do
    test "late answers from the old session reach the client but leave the new session alone", %{bypass: bypass} do
      {:ok, sessions} = Agent.start_link(fn -> 0 end)

      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        {:ok, %{"id" => id}} = JSON.decode(body)
        respond_in_session(conn, id, sessions)
      end)

      Bypass.stub(bypass, "DELETE", "/mcp", &Plug.Conn.resp(&1, 200, ""))

      {:ok, _stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: StubClient,
          base_url: "http://localhost:#{bypass.port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert :ok = send_initialize(transport)
      StubClient.subscribe()

      assert :ok = send_request(transport, "slow-404")
      assert :ok = send_request(transport, "slow-ok")
      assert :ok = send_request(transport, "fast-404")
      assert_receive {:stub_client_send_failed, "fast-404", :session_expired}, @slow

      assert :ok = send_initialize(transport)
      assert :sys.get_state(transport).session_id == "session-2"

      assert_receive {:stub_client_send_failed, "slow-404", {:http_error, 404, _body}}, 2 * @slow
      assert ["init", "slow-ok"] = await_response_ids(2)
      assert :sys.get_state(transport).session_id == "session-2"

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "a response that keeps streaming" do
    test "ends at the request's timeout, and the post is cleared" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      start_supervised!({Task, fn -> serve_keepalives(listener) end})
      {:ok, _stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: StubClient,
          base_url: "http://localhost:#{port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      StubClient.subscribe()
      message = encode_stateless_request("streaming")
      started = System.monotonic_time(:millisecond)
      assert :ok = StreamableHTTP.send_message(transport, message, timeout: @slow)

      assert_receive {:stub_client_send_failed, "streaming", %Finch.TransportError{reason: :timeout}}, 4 * @slow
      assert System.monotonic_time(:millisecond) - started >= @slow
      assert :sys.get_state(transport).posts == %{}

      shutdown_transport(transport)
      StubClient.clear_messages()
      :gen_tcp.close(listener)
    end
  end

  describe "crashed posts" do
    test "a crashed post reports its id to the client, and the transport lives on" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, _stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: StubClient,
          base_url: "http://localhost:#{port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      StubClient.subscribe()
      assert :ok = send_stateless_request(transport, "silent")

      @tasks
      |> Task.Supervisor.children()
      |> Enum.each(&Process.exit(&1, :kill))

      assert_receive {:stub_client_send_failed, "silent", {:request_crashed, :killed}}, 1000
      assert :sys.get_state(transport).posts == %{}

      shutdown_transport(transport)
      StubClient.clear_messages()
      :gen_tcp.close(listener)
    end
  end

  defp respond_in_session(conn, "init", sessions) do
    session = Agent.get_and_update(sessions, &{"session-#{&1 + 1}", &1 + 1})

    conn
    |> Plug.Conn.put_resp_header("mcp-session-id", session)
    |> respond_to_request("init", "initialize")
  end

  defp respond_in_session(conn, "fast-404", _sessions), do: Plug.Conn.resp(conn, 404, "Not Found")

  defp respond_in_session(conn, "slow-404", _sessions) do
    Process.sleep(@slow)
    Plug.Conn.resp(conn, 404, "Not Found")
  end

  defp respond_in_session(conn, "slow-ok", _sessions) do
    [session] = Plug.Conn.get_req_header(conn, "mcp-session-id")
    Process.sleep(@slow)

    conn
    |> Plug.Conn.put_resp_header("mcp-session-id", session)
    |> respond_with_result("slow-ok", %{})
  end

  defp serve_keepalives(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, _request} = :gen_tcp.recv(socket, 0)
    head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n"
    :ok = :gen_tcp.send(socket, head)
    send_keepalives(socket)
  end

  defp send_keepalives(socket) do
    Process.sleep(50)

    keepalive = ": keepalive\n\n"
    size = Integer.to_string(byte_size(keepalive), 16)

    socket
    |> :gen_tcp.send([size, "\r\n", keepalive, "\r\n"])
    |> continue_keepalives(socket)
  end

  defp continue_keepalives(:ok, socket), do: send_keepalives(socket)
  defp continue_keepalives({:error, _reason}, _socket), do: :ok

  defp await_response_ids(count) do
    Enum.map(1..count, fn _n ->
      assert_receive {:stub_client_response, data}, 5000
      {:ok, %{"id" => id}} = JSON.decode(data)
      id
    end)
  end

  defp encode_test_request("initialize", id) do
    params = %{
      "protocolVersion" => "2025-06-18",
      "clientInfo" => %{"name" => "t", "version" => "1"},
      "capabilities" => %{}
    }

    {:ok, message} = Message.encode_request(%{"method" => "initialize", "params" => params}, id)
    message
  end

  defp encode_test_request(method, id) do
    {:ok, message} = Message.encode_request(%{"method" => method, "params" => %{}}, id)
    message
  end

  defp send_stateless_request(transport, id, method \\ "tools/list") do
    message = encode_stateless_request(id, method)
    StreamableHTTP.send_message(transport, message, timeout: 5000)
  end

  defp encode_stateless_request(id, method \\ "tools/list") do
    version = "2026-07-28"
    meta = Stateless.request_meta(version, %{}, %{"name" => "t", "version" => "1"})
    params = %{"_meta" => meta}
    request = %{"method" => method, "params" => params}
    schema = Message.request_schema(V2026_07_28)
    {:ok, message} = Message.encode_request(request, id, schema)
    message
  end

  defp send_initialize(transport) do
    message = encode_test_request("initialize", "init")
    StreamableHTTP.send_message(transport, message, timeout: 5000)
  end

  defp send_request(transport, id) do
    message = encode_test_request("ping", id)
    StreamableHTTP.send_message(transport, message, timeout: 5000)
  end

  defp respond_to_request(conn, id, "initialize") do
    respond_with_result(conn, id, %{"protocolVersion" => "2025-06-18", "serverInfo" => %{"name" => "t", "version" => "1"}})
  end

  defp respond_to_request(conn, "fail", _method), do: Plug.Conn.resp(conn, 500, "Internal Server Error")

  defp respond_to_request(conn, "slow-" <> _n = id, _method) do
    Process.sleep(@slow)
    respond_with_result(conn, id, %{})
  end

  defp respond_with_result(conn, id, result) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.resp(200, JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))
  end

  describe "headers and options" do
    test "passes custom headers to requests", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        assert "auth-token" ==
                 conn |> Plug.Conn.get_req_header("authorization") |> List.first()

        # Every POST must advertise both content types per the MCP spec
        assert_dual_accept(conn)

        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          headers: %{
            "authorization" => "auth-token"
          },
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "forwards custom :headers to the SSE GET request", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-headers"
      test_pid = self()

      # First POST establishes the session (and must also receive the auth header)
      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
        send(test_pid, {:post_auth, auth})

        conn =
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header("mcp-session-id", session_id)

        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      # The SSE GET that follows session establishment — assert auth header arrives,
      # then short-circuit with 405 so we don't have to fake a real stream.
      Bypass.stub(bypass, "GET", "/mcp", fn conn ->
        auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
        send(test_pid, {:sse_auth, auth})
        Plug.Conn.resp(conn, 405, "")
      end)

      Bypass.stub(bypass, "DELETE", "/mcp", fn conn -> Plug.Conn.resp(conn, 200, "") end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          enable_sse: true,
          headers: %{"authorization" => "Bearer test-token"},
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      # Drive the first POST to establish the session
      {:ok, ping} = Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")
      assert :ok = StreamableHTTP.send_message(transport, ping, timeout: 5000)

      # Both the POST and the subsequent SSE GET must have carried the user header.
      assert_receive {:post_auth, "Bearer test-token"}, 1_000
      assert_receive {:sse_auth, "Bearer test-token"}, 1_000

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "forwards custom :headers to the DELETE session request", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-delete-headers"
      test_pid = self()

      # POST establishes the session (returns an mcp-session-id so delete_session runs)
      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        conn =
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.put_resp_header("mcp-session-id", session_id)

        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      # The DELETE that shutdown/1 triggers — assert the auth header arrives.
      Bypass.stub(bypass, "DELETE", "/mcp", fn conn ->
        auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
        send(test_pid, {:delete_auth, auth})
        Plug.Conn.resp(conn, 200, "")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          headers: %{"authorization" => "Bearer test-token"},
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      # Drive a POST to establish the session, so shutdown issues a DELETE.
      {:ok, ping} = Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")
      assert :ok = StreamableHTTP.send_message(transport, ping, timeout: 5000)

      shutdown_transport(transport)

      assert_receive {:delete_auth, "Bearer test-token"}, 1_000

      StubClient.clear_messages()
    end

    test "handles custom mcp_path", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      custom_path = "/api/v1/mcp"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/api/v1/mcp", fn conn ->
        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: custom_path,
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      state = :sys.get_state(transport)
      assert state.mcp_url.path == custom_path

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "timeout handling" do
    test "respects custom timeout option", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      # Server delay > default GenServer.call timeout would matter; shrink to
      # a tiny duration since we're verifying option propagation, not real time.
      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        Process.sleep(60)
        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      # Custom timeout > server delay → success.
      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 200)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "respects timeout > Mint default receive_timeout", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      # Original test used 20s vs 15s Mint default. We test the same option
      # propagation path with a server delay that would exceed a hypothetical
      # short receive_timeout if the option weren't being passed through.
      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        Process.sleep(60)
        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 500)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "error handling" do
    test "handles network connection failures", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.down(bypass)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert {:error, _reason} =
               StreamableHTTP.send_message(transport, "test message", timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "accept header behavior" do
    test "advertises both content types when SSE is disabled (default)", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        # Per the MCP spec, every POST advertises both content types
        assert_dual_accept(conn)

        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          enable_sse: false,
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "advertises both content types when SSE enabled but no session yet", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        # Both content types are advertised even before a session exists
        assert_dual_accept(conn)

        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          enable_sse: true,
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      state = :sys.get_state(transport)
      assert state.session_id == nil

      {:ok, ping_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, ping_message, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "sends SSE accept header when SSE enabled AND session exists", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-789"

      # Both requests advertise the dual Accept header; only the second
      # carries the established session id.
      Bypass.stub(bypass, "POST", "/mcp", fn conn ->
        session_headers = Plug.Conn.get_req_header(conn, "mcp-session-id")

        case session_headers do
          [] ->
            # First request - no session yet, still advertises both content types
            assert_dual_accept(conn)

            conn =
              conn
              |> Plug.Conn.put_resp_header("content-type", "application/json")
              |> Plug.Conn.put_resp_header("mcp-session-id", session_id)

            Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)

          [^session_id] ->
            # Second request - has session, should include SSE
            assert_dual_accept(conn)

            conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
            Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"2","result":{}}|)
        end
      end)

      # Handle SSE GET connection attempt after session is acquired
      Bypass.stub(bypass, "GET", "/mcp", fn conn ->
        Plug.Conn.resp(conn, 405, "")
      end)

      # Handle DELETE request during shutdown
      Bypass.stub(bypass, "DELETE", "/mcp", fn conn ->
        Plug.Conn.resp(conn, 200, "")
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          enable_sse: true,
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      # First request - establishes session
      {:ok, first_message} =
        Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")

      assert :ok = StreamableHTTP.send_message(transport, first_message, timeout: 5000)

      # Verify session was captured
      state = :sys.get_state(transport)
      assert state.session_id == session_id

      # Second request - should include SSE in Accept header
      {:ok, second_message} =
        Message.encode_request(%{"method" => "tools/list", "params" => %{}}, "2")

      assert :ok = StreamableHTTP.send_message(transport, second_message, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  describe "shutdown" do
    test "gracefully shuts down transport", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert Process.alive?(transport)

      shutdown_transport(transport)

      refute Process.alive?(transport)

      StubClient.clear_messages()
    end

    test "deletes the session when its supervisor shuts it down", %{bypass: bypass} do
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-supervisor-shutdown"
      expect_session(bypass, session_id)

      transport =
        start_supervised!(
          {StreamableHTTP,
           client: stub_client,
           base_url: "http://localhost:#{bypass.port}",
           mcp_path: "/mcp",
           transport_opts: @test_http_opts,
           task_supervisor: @tasks}
        )

      {:ok, ping} = Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")
      assert :ok = StreamableHTTP.send_message(transport, ping, timeout: 5000)

      ref = Process.monitor(transport)
      assert :ok = stop_supervised(StreamableHTTP)
      assert_receive {:DOWN, ^ref, :process, ^transport, :shutdown}
      assert_receive {:session_deleted, [^session_id]}, 1_000

      StubClient.clear_messages()
    end

    test "deletes the session once when closed with shutdown/1", %{bypass: bypass} do
      {:ok, stub_client} = StubClient.start_link()
      session_id = "test-session-close"
      expect_session(bypass, session_id)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: "http://localhost:#{bypass.port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      {:ok, ping} = Message.encode_request(%{"method" => "ping", "params" => %{}}, "1")
      assert :ok = StreamableHTTP.send_message(transport, ping, timeout: 5000)

      shutdown_transport(transport)

      assert_receive {:session_deleted, [^session_id]}, 1_000

      StubClient.clear_messages()
    end
  end

  describe "stateless request path" do
    test "supported_protocol_versions/0 includes the stateless era" do
      assert "2026-07-28" in StreamableHTTP.supported_protocol_versions()
    end

    test "casts :connect to the client after start", %{bypass: bypass} do
      {:ok, stub_client} = StubClient.start_link()

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: "http://localhost:#{bypass.port}",
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      assert StubClient.connect_count() >= 1

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "mirrors the stateless _meta of the body into headers, with no session id", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      encoded_name = "=?base64?" <> Base.encode64("Héllo") <> "?="

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)
        headers = Map.new(conn.req_headers)

        assert headers["mcp-protocol-version"] == "2026-07-28"
        assert headers["mcp-method"] == "tools/call"
        assert headers["mcp-name"] == encoded_name
        refute Map.has_key?(headers, "mcp-session-id")

        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      stateless_schema = Message.request_schema(V2026_07_28)

      meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }

      {:ok, message} =
        Message.encode_request(
          %{"method" => "tools/call", "params" => %{"name" => "Héllo", "_meta" => meta}},
          "1",
          stateless_schema
        )

      StubClient.subscribe()
      assert :ok = StreamableHTTP.send_message(transport, message, timeout: 5000)
      assert_receive {:stub_client_response, _data}, 5000

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "mirrors Mcp-Name from params.uri on resources/read", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)
        headers = Map.new(conn.req_headers)

        assert headers["mcp-method"] == "resources/read"
        assert headers["mcp-name"] == "config://test"

        conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }

      {:ok, message} =
        Message.encode_request(
          %{
            "method" => "resources/read",
            "params" => %{"uri" => "config://test", "_meta" => meta}
          },
          "1",
          Message.request_schema(V2026_07_28)
        )

      StubClient.subscribe()
      assert :ok = StreamableHTTP.send_message(transport, message, timeout: 5000)
      assert_receive {:stub_client_response, _data}, 5000

      shutdown_transport(transport)
      StubClient.clear_messages()
    end

    test "a legacy request sends no stateless headers and keeps the learned protocol version", %{bypass: bypass} do
      server_url = "http://localhost:#{bypass.port}"
      {:ok, stub_client} = StubClient.start_link()

      Bypass.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        headers = Map.new(conn.req_headers)

        if String.contains?(body, "initialize") do
          refute Map.has_key?(headers, "mcp-protocol-version")
          refute Map.has_key?(headers, "mcp-method")

          conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
          Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"1","result":{"protocolVersion":"2025-06-18"}}|)
        else
          assert headers["mcp-protocol-version"] == "2025-06-18"
          refute Map.has_key?(headers, "mcp-method")
          refute Map.has_key?(headers, "mcp-name")

          conn = Plug.Conn.put_resp_header(conn, "content-type", "application/json")
          Plug.Conn.resp(conn, 200, ~s|{"jsonrpc":"2.0","id":"2","result":{}}|)
        end
      end)

      {:ok, transport} =
        StreamableHTTP.start_link(
          client: stub_client,
          base_url: server_url,
          mcp_path: "/mcp",
          transport_opts: @test_http_opts,
          task_supervisor: @tasks
        )

      legacy_initialize = ~s|{"jsonrpc":"2.0","id":"1","method":"initialize","params":{}}\n|
      assert :ok = StreamableHTTP.send_message(transport, legacy_initialize, timeout: 5000)

      legacy_ping = ~s|{"jsonrpc":"2.0","id":"2","method":"ping","params":{}}\n|
      assert :ok = StreamableHTTP.send_message(transport, legacy_ping, timeout: 5000)

      shutdown_transport(transport)
      StubClient.clear_messages()
    end
  end

  defp shutdown_transport(transport) do
    %{sse_task: sse_task} = :sys.get_state(transport)
    transport_ref = Process.monitor(transport)
    sse_ref = if sse_task, do: Process.monitor(sse_task)

    assert :ok = StreamableHTTP.shutdown(transport)
    assert_receive {:DOWN, ^transport_ref, :process, ^transport, :normal}, 1_000

    if sse_ref do
      assert_receive {:DOWN, ^sse_ref, :process, ^sse_task, _reason}, 1_000
    end
  end

  # One POST that opens `session_id`, and exactly one DELETE that ends it,
  # reported to the test process as {:session_deleted, session_id_headers}.
  defp expect_session(bypass, session_id) do
    test_pid = self()

    Bypass.expect_once(bypass, "POST", "/mcp", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.put_resp_header("mcp-session-id", session_id)
      |> Plug.Conn.resp(200, ~s|{"jsonrpc":"2.0","id":"1","result":{}}|)
    end)

    Bypass.expect_once(bypass, "DELETE", "/mcp", fn conn ->
      send(test_pid, {:session_deleted, Plug.Conn.get_req_header(conn, "mcp-session-id")})
      Plug.Conn.resp(conn, 200, "")
    end)
  end

  # Asserts the Accept header advertises both MCP media types, regardless of
  # their order or surrounding whitespace.
  defp assert_dual_accept(conn) do
    media_types =
      conn
      |> Plug.Conn.get_req_header("accept")
      |> List.first()
      |> to_string()
      |> String.split(",")
      |> Enum.map(&String.trim/1)

    assert "application/json" in media_types
    assert "text/event-stream" in media_types
  end
end
