defmodule Anubis.Server.SessionTest do
  use Anubis.MCP.Case, async: false

  alias Anubis.MCP.Message
  alias Anubis.Server.Frame
  alias Anubis.Server.Registry
  alias Anubis.Server.Session
  alias Anubis.Server.TaskStore.Local

  require Message

  @moduletag capture_log: true

  describe "start_link/1" do
    test "starts a session with valid options" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_name = Registry.session_name(StubServer, "test-session")

      assert {:ok, pid} =
               Session.start_link(
                 session_id: "test-session",
                 server_module: StubServer,
                 name: session_name,
                 transport: [layer: StubTransport, name: transport_name],
                 task_supervisor: task_sup
               )

      assert Process.alive?(pid)
    end
  end

  describe "initialize _meta passthrough" do
    test "carries params._meta and clientInfo._meta through to session state and context" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "meta_session_#{System.unique_integer()}"
      session_name = Registry.session_name(StubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :meta_session
        )

      client_info = %{"name" => "TestClient", "version" => "1.0.0", "_meta" => %{"tenant" => "t-1"}}

      init_msg =
        "2025-03-26"
        |> init_request(client_info)
        |> put_in(["params", "_meta"], %{"appId" => "acme"})

      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      init_notification = build_notification("notifications/initialized", %{})
      assert :ok = GenServer.cast(session, {:mcp_notification, init_notification, %{}})

      state = :sys.get_state(session)
      assert state.init_meta == %{"appId" => "acme"}
      assert state.client_info == client_info
      assert state.frame.context.init_meta == %{"appId" => "acme"}
      assert state.frame.context.client_info["_meta"] == %{"tenant" => "t-1"}
    end

    test "defaults init_meta to empty map when client sends none" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "no_meta_session_#{System.unique_integer()}"
      session_name = Registry.session_name(StubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :no_meta_session
        )

      init_msg = init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})
      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      state = :sys.get_state(session)
      assert state.init_meta == %{}
    end
  end

  describe "initialize telemetry" do
    test "response event metadata carries client_info" do
      test_pid = self()
      handler_id = "test-init-telemetry-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:anubis_mcp | Anubis.Telemetry.event_server_response()],
        fn _e, _m, meta, _c -> send(test_pid, {:server_response, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "init_telemetry_session_#{System.unique_integer()}"
      session_name = Registry.session_name(StubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :init_telemetry_session
        )

      client_info = %{"name" => "TestClient", "version" => "1.0.0"}
      init_msg = init_request("2025-03-26", client_info)

      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      assert_receive {:server_response, %{method: "initialize", status: :success, client_info: ^client_info}}, 500
    end
  end

  describe "handle_call/3 for messages" do
    setup :initialized_server

    test "rejects requests when not initialized" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      task_sup = Registry.task_supervisor_name(StubServer)
      session_name = Registry.session_name(StubServer, "not_initialized")

      session =
        start_supervised!(
          {Session,
           session_id: "not_initialized",
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :uninit_session
        )

      request = build_request("tools/list", %{}, 123)

      assert {:ok, encoded} =
               GenServer.call(session, {:mcp_request, request, %{}})

      assert {:ok, [decoded]} = Message.decode(encoded)
      # error must echo the request id, else the client can't correlate the reply
      assert decoded["id"] == 123
      assert decoded["error"]["data"]["message"] == "Server not initialized"
    end

    test "accepts requests after initialize without notifications/initialized" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      task_sup = Registry.task_supervisor_name(StubServer)
      session_name = Registry.session_name(StubServer, "init_no_notification")

      session =
        start_supervised!(
          {Session,
           session_id: "init_no_notification",
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :init_no_notification_session
        )

      init_msg =
        init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})

      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      request = build_request("tools/list", %{}, 124)

      assert {:ok, encoded} =
               GenServer.call(session, {:mcp_request, request, %{}})

      assert {:ok, [decoded]} = Message.decode(encoded)
      assert decoded["id"] == 124
      refute decoded["error"]
      assert decoded["result"]["tools"]
    end

    test "accept ping requests when not initialized" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      task_sup = Registry.task_supervisor_name(StubServer)
      session_name = Registry.session_name(StubServer, "ping_uninit")

      session =
        start_supervised!(
          {Session,
           session_id: "ping_uninit",
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :ping_session
        )

      request = build_request("ping", 123)
      assert {:ok, _} = GenServer.call(session, {:mcp_request, request, %{}})
    end
  end

  describe "handle_cast/2 for notifications" do
    setup :initialized_server

    test "handles notifications", %{server: session} do
      notification =
        build_notification("notifications/cancelled", %{"requestId" => 1})

      assert :ok =
               GenServer.cast(session, {:mcp_notification, notification, %{}})
    end

    test "handles initialize notification", %{server: session} do
      notification = build_notification("notifications/initialized", %{})

      assert :ok =
               GenServer.cast(session, {:mcp_notification, notification, %{}})
    end
  end

  describe "send_notification/3" do
    setup :initialized_server

    test "sends a log message as the spec's notifications/message", %{server: session, transport: transport} do
      :ok = StubTransport.set_test_pid(transport, self())

      assert :ok = Anubis.Server.send_log_message(:info, "hello", %{"index" => "products"})

      assert_receive {:send_notification, "notifications/message", params}
      assert params == %{"level" => "info", "data" => %{"message" => "hello", "data" => %{"index" => "products"}}}

      send(session, {:send_notification, "notifications/message", params})

      assert_receive {:send_message, data}, 200
      assert {:ok, [decoded]} = Message.decode(data)
      assert decoded["method"] == "notifications/message"
      assert decoded["params"]["level"] == "info"
    end

    test "sends only messages at or above the level the client set", %{server: session, transport: transport} do
      :ok = StubTransport.set_test_pid(transport, self())
      set_level = build_request("logging/setLevel", %{"level" => "warning"}, "set-level")
      assert {:ok, _} = GenServer.call(session, {:mcp_request, set_level, %{}})

      send(session, {:send_notification, "notifications/message", %{"level" => "info", "data" => "chatter"}})
      send(session, {:send_notification, "notifications/message", %{"level" => "error", "data" => "broken"}})

      assert_receive {:send_message, data}, 200
      assert {:ok, [%{"params" => %{"level" => "error"}}]} = Message.decode(data)
      refute_received {:send_message, _}
    end

    test "a log message without data carries the message as its data" do
      Anubis.Server.send_log_message(:warning, "disk almost full")

      assert_receive {:send_notification, "notifications/message", %{"level" => "warning", "data" => "disk almost full"}}
    end
  end

  describe "send_resource_updated subscription gating" do
    setup :initialized_server

    test "emits notification when URI is subscribed", %{server: session, transport: transport} do
      :ok = StubTransport.set_test_pid(transport, self())

      :sys.replace_state(session, fn state ->
        %{state | frame: Frame.subscribe_resource(state.frame, "file:///watched")}
      end)

      send(session, {:send_resource_update, "file:///watched", %{"uri" => "file:///watched"}})

      assert_receive {:send_message, data}, 200
      assert {:ok, [decoded]} = Message.decode(data)
      assert decoded["method"] == "notifications/resources/updated"
      assert decoded["params"]["uri"] == "file:///watched"
    end

    test "drops notification silently when URI is not subscribed", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      send(session, {:send_resource_update, "file:///not-watched", %{"uri" => "file:///not-watched"}})

      refute_receive {:send_message, _}, 100
    end

    test "Server.send_resource_updated/2 routes through the gate", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      # :sys.replace_state runs its callback inside the session process,
      # so self() inside the helper resolves to the session pid — the
      # condition send_resource_updated/2 requires of its callers.
      :sys.replace_state(session, fn state ->
        new_frame = Frame.subscribe_resource(state.frame, "file:///watched")
        Anubis.Server.send_resource_updated("file:///watched")
        %{state | frame: new_frame}
      end)

      assert_receive {:send_message, data}, 200
      assert {:ok, [decoded]} = Message.decode(data)
      assert decoded["method"] == "notifications/resources/updated"
      assert decoded["params"]["uri"] == "file:///watched"
    end
  end

  describe "session expiration" do
    test "session expires after idle timeout" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "test_session_#{System.unique_integer()}"
      session_name = Registry.session_name(StubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup,
           session_idle_timeout: 50},
          id: :expiry_session
        )

      ref = Process.monitor(session)

      init_msg =
        init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})

      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      init_notification = build_notification("notifications/initialized", %{})
      assert :ok = GenServer.cast(session, {:mcp_notification, init_notification, %{}})

      assert_receive {:DOWN, ^ref, :process, _, _}, 500
    end

    test "session timer resets on activity" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "reset_session_#{System.unique_integer()}"
      session_name = Registry.session_name(StubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup,
           session_idle_timeout: 80},
          id: :reset_session
        )

      ref = Process.monitor(session)

      init_msg =
        init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})

      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      init_notification = build_notification("notifications/initialized", %{})
      assert :ok = GenServer.cast(session, {:mcp_notification, init_notification, %{}})

      for _ <- 1..3 do
        Process.sleep(40)
        ping = build_request("ping", %{}, System.unique_integer())
        assert {:ok, _} = GenServer.call(session, {:mcp_request, ping, %{}})
        assert Process.alive?(session)
      end

      assert_receive {:DOWN, ^ref, :process, _, _}, 500
    end

    test "notifications reset expiry timer" do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "notif_session_#{System.unique_integer()}"
      session_name = Registry.session_name(StubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup,
           session_idle_timeout: 80},
          id: :notif_session
        )

      ref = Process.monitor(session)

      init_msg =
        init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})

      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      init_notification = build_notification("notifications/initialized", %{})
      assert :ok = GenServer.cast(session, {:mcp_notification, init_notification, %{}})

      for _ <- 1..3 do
        Process.sleep(40)

        notification =
          build_notification("notifications/message", %{
            "level" => "info",
            "data" => "test"
          })

        assert :ok =
                 GenServer.cast(
                   session,
                   {:mcp_notification, notification, %{}}
                 )

        assert Process.alive?(session)
      end

      assert_receive {:DOWN, ^ref, :process, _, _}, 500
    end
  end

  describe "sampling requests" do
    setup context do
      context
      |> Map.put(:client_capabilities, context[:client_capabilities] || %{"sampling" => %{}})
      |> initialized_server()
    end

    test "server can send sampling request to client", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      messages = [
        %{"role" => "user", "content" => %{"type" => "text", "text" => "Hello"}}
      ]

      send(
        session,
        {:send_sampling_request,
         %{
           "messages" => messages,
           "systemPrompt" => "You are a helpful assistant",
           "maxTokens" => 100
         }, 30_000}
      )

      Process.sleep(10)

      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)

      assert Message.is_request(decoded)
      assert decoded["method"] == "sampling/createMessage"
      assert decoded["params"]["messages"] == messages
      assert decoded["params"]["systemPrompt"] == "You are a helpful assistant"
      assert decoded["params"]["maxTokens"] == 100

      request_id = decoded["id"]

      response = %{
        "id" => request_id,
        "result" => %{
          "role" => "assistant",
          "content" => %{"type" => "text", "text" => "Hello! How can I help you?"},
          "model" => "test-model",
          "stopReason" => "endTurn"
        }
      }

      :ok = GenServer.cast(session, {:mcp_response, response, %{}})

      Process.sleep(10)

      state = :sys.get_state(session)
      assert state.frame.assigns.last_sampling_response == response["result"]
      assert state.frame.assigns.last_sampling_request_id == request_id
    end

    @tag protocol_version: "2025-11-25"
    @tag client_capabilities: %{"sampling" => %{"tools" => %{}}}
    test "server sends sampling tools and accepts a tool_use result", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      messages = [
        %{"role" => "user", "content" => %{"type" => "text", "text" => "Weather?"}}
      ]

      tools = [
        %{
          "name" => "weather",
          "inputSchema" => %{"type" => "object"}
        }
      ]

      send(
        session,
        {:send_sampling_request,
         %{
           "messages" => messages,
           "maxTokens" => 100,
           "tools" => tools,
           "toolChoice" => %{"mode" => "required"}
         }, 30_000}
      )

      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      assert decoded["params"]["tools"] == tools
      assert decoded["params"]["toolChoice"] == %{"mode" => "required"}

      result = %{
        "role" => "assistant",
        "content" => %{
          "type" => "tool_use",
          "id" => "call-1",
          "name" => "weather",
          "input" => %{}
        },
        "model" => "test-model",
        "stopReason" => "toolUse"
      }

      :ok = GenServer.cast(session, {:mcp_response, %{"id" => decoded["id"], "result" => result}, %{}})

      state = :sys.get_state(session)
      assert state.frame.assigns.last_sampling_response == result
    end

    @tag protocol_version: "2025-06-18"
    @tag client_capabilities: %{"sampling" => %{"tools" => %{}}}
    test "server does not send sampling tools on older protocol versions", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      send(
        session,
        {:send_sampling_request,
         %{
           "messages" => [],
           "maxTokens" => 100,
           "toolChoice" => %{"mode" => "auto"}
         }, 30_000}
      )

      refute_receive {:send_message, _}
      assert :sys.get_state(session).server_requests == %{}
    end

    @tag protocol_version: "2025-11-25"
    @tag client_capabilities: %{"sampling" => %{}}
    test "server does not send sampling tools without the client capability", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      send(
        session,
        {:send_sampling_request,
         %{
           "messages" => [],
           "maxTokens" => 100,
           "tools" => []
         }, 30_000}
      )

      refute_receive {:send_message, _}
      assert :sys.get_state(session).server_requests == %{}
    end

    test "server handles sampling request timeout", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      messages = [
        %{"role" => "user", "content" => %{"type" => "text", "text" => "Hello"}}
      ]

      send(session, {:send_sampling_request, %{"messages" => messages, "maxTokens" => 100}, 30_000})

      Process.sleep(10)

      assert_receive {:send_message, _request_data}

      state = :sys.get_state(session)
      assert map_size(state.server_requests) == 1
    end

    test "server handles sampling error response", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      messages = [
        %{"role" => "user", "content" => %{"type" => "text", "text" => "Hello"}}
      ]

      send(session, {:send_sampling_request, %{"messages" => messages, "maxTokens" => 100}, 30_000})

      Process.sleep(10)

      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      request_id = decoded["id"]

      error_response = %{
        "id" => request_id,
        "error" => %{
          "code" => -32_600,
          "message" => "Client doesn't support sampling"
        }
      }

      :ok =
        GenServer.cast(session, {:mcp_response, error_response, %{}})

      Process.sleep(10)

      state = :sys.get_state(session)
      assert map_size(state.server_requests) == 0
    end
  end

  describe "elicitation requests" do
    setup context do
      context
      |> Map.put(:client_capabilities, %{"elicitation" => %{}})
      |> initialized_server()
    end

    @schema %{
      "type" => "object",
      "properties" => %{"name" => %{"type" => "string"}},
      "required" => ["name"]
    }

    test "server emits elicitation/create on the wire", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      params = %{"message" => "Name?", "requestedSchema" => @schema}
      send(session, {:send_elicitation_request, params, @schema, 30_000})

      Process.sleep(10)

      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      assert Message.is_request(decoded)
      assert decoded["method"] == "elicitation/create"
      assert decoded["params"]["message"] == "Name?"
      assert decoded["params"]["requestedSchema"] == @schema
    end

    test "accept response routes to handle_elicitation/3", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      params = %{"message" => "Name?", "requestedSchema" => @schema}
      send(session, {:send_elicitation_request, params, @schema, 30_000})

      Process.sleep(10)
      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      request_id = decoded["id"]

      response = %{
        "id" => request_id,
        "result" => %{"action" => "accept", "content" => %{"name" => "octocat"}}
      }

      :ok = GenServer.cast(session, {:mcp_response, response, %{}})
      Process.sleep(10)

      state = :sys.get_state(session)
      assert state.frame.assigns.last_elicitation_response == response["result"]
      assert state.frame.assigns.last_elicitation_request_id == request_id
      assert map_size(state.server_requests) == 0
    end

    test "decline response routes to handle_elicitation/3", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      params = %{"message" => "Name?", "requestedSchema" => @schema}
      send(session, {:send_elicitation_request, params, @schema, 30_000})

      Process.sleep(10)
      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      request_id = decoded["id"]

      response = %{"id" => request_id, "result" => %{"action" => "decline"}}
      :ok = GenServer.cast(session, {:mcp_response, response, %{}})
      Process.sleep(10)

      state = :sys.get_state(session)
      assert state.frame.assigns.last_elicitation_response["action"] == "decline"
    end

    test "invalid content does not reach handle_elicitation/3", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      params = %{"message" => "Name?", "requestedSchema" => @schema}
      send(session, {:send_elicitation_request, params, @schema, 30_000})

      Process.sleep(10)
      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      request_id = decoded["id"]

      response = %{
        "id" => request_id,
        "result" => %{"action" => "accept", "content" => %{"name" => 42}}
      }

      :ok = GenServer.cast(session, {:mcp_response, response, %{}})
      Process.sleep(10)

      state = :sys.get_state(session)
      refute Map.has_key?(state.frame.assigns, :last_elicitation_response)
    end

    test "send_elicitation_request rejects invalid schema synchronously" do
      bad_schema = %{
        "type" => "object",
        "properties" => %{"x" => %{"type" => "object"}}
      }

      assert {:error, _} = Anubis.Server.send_elicitation_request("hi", bad_schema)
    end
  end

  describe "url elicitation requests" do
    setup do
      initialized_server(%{
        client_capabilities: %{"elicitation" => %{"url" => %{}}},
        protocol_version: "2025-11-25"
      })
    end

    @url_params %{
      "mode" => "url",
      "message" => "Authorize access",
      "elicitationId" => "e-1",
      "url" => "https://example.com/authorize"
    }

    test "server emits a url mode elicitation/create on the wire", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      send(session, {:send_url_elicitation_request, @url_params, 30_000})
      Process.sleep(10)

      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)
      assert decoded["method"] == "elicitation/create"
      assert decoded["params"] == @url_params
    end

    test "a url mode accept carries no content", %{server: session, transport: transport} do
      :ok = StubTransport.set_test_pid(transport, self())

      send(session, {:send_url_elicitation_request, @url_params, 30_000})
      Process.sleep(10)
      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)

      response = %{
        "id" => decoded["id"],
        "result" => %{"action" => "accept"}
      }

      :ok = GenServer.cast(session, {:mcp_response, response, %{}})
      Process.sleep(10)

      state = :sys.get_state(session)
      assert state.frame.assigns.last_elicitation_response == %{"action" => "accept"}
      assert map_size(state.server_requests) == 0
    end

    test "a url mode accept carrying content never reaches the callback", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      send(session, {:send_url_elicitation_request, @url_params, 30_000})
      Process.sleep(10)
      assert_receive {:send_message, request_data}
      assert {:ok, [decoded]} = Message.decode(request_data)

      response = %{
        "id" => decoded["id"],
        "result" => %{"action" => "accept", "content" => %{"anything" => "goes"}}
      }

      :ok = GenServer.cast(session, {:mcp_response, response, %{}})
      Process.sleep(10)

      state = :sys.get_state(session)
      refute Map.has_key?(state.frame.assigns, :last_elicitation_response)
      assert map_size(state.server_requests) == 0
    end
  end

  describe "url elicitation against an older protocol version" do
    setup do
      initialized_server(%{
        client_capabilities: %{"elicitation" => %{"url" => %{}}},
        protocol_version: "2025-06-18"
      })
    end

    test "the request is dropped rather than encoded against the older schema", %{
      server: session,
      transport: transport
    } do
      :ok = StubTransport.set_test_pid(transport, self())

      params = %{
        "mode" => "url",
        "message" => "Authorize access",
        "elicitationId" => "e-1",
        "url" => "https://example.com/authorize"
      }

      send(session, {:send_url_elicitation_request, params, 30_000})
      Process.sleep(10)

      state = :sys.get_state(session)
      assert map_size(state.server_requests) == 0
      refute_received {:send_message, _}
    end
  end

  describe "url elicitation against a form-only client" do
    setup do
      initialized_server(%{
        client_capabilities: %{"elicitation" => %{}},
        protocol_version: "2025-11-25"
      })
    end

    test "the request is dropped rather than sent", %{server: session, transport: transport} do
      :ok = StubTransport.set_test_pid(transport, self())

      params = %{
        "mode" => "url",
        "message" => "Authorize access",
        "elicitationId" => "e-1",
        "url" => "https://example.com/authorize"
      }

      send(session, {:send_url_elicitation_request, params, 30_000})
      Process.sleep(10)

      state = :sys.get_state(session)
      assert map_size(state.server_requests) == 0
      refute_received {:send_message, _}
    end
  end

  describe "tool_call telemetry :is_error metadata" do
    setup do
      test_pid = self()
      handler_id = "test-tool-call-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:anubis_mcp, :server, :tool_call, :stop],
        fn _e, _m, meta, _c -> send(test_pid, {:tool_call_stop, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      transport_name = Registry.transport_name(TasksStubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(TasksStubServer)
      start_supervised!({Task.Supervisor, name: task_sup})

      session_id = "tool-call-telemetry-#{System.unique_integer([:positive])}"
      session_name = Registry.session_name(TasksStubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: TasksStubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup}
        )

      init_msg = init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})
      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      init_notification = build_notification("notifications/initialized", %{})
      assert :ok = GenServer.cast(session, {:mcp_notification, init_notification, %{}})

      %{session: session}
    end

    test "is_error is false for a successful tool call", %{session: session} do
      request = build_request("tools/call", %{"name" => "no_tasks", "arguments" => %{}}, 1)

      assert {:ok, _} = GenServer.call(session, {:mcp_request, request, %{}})
      assert_receive {:tool_call_stop, %{tool: "no_tasks", is_error: false}}, 500
    end

    test "is_error is true when the tool itself reports a CallToolResult error", %{session: session} do
      request =
        build_request(
          "tools/call",
          %{"name" => "always_fails", "arguments" => %{"reason" => "boom"}},
          2
        )

      assert {:ok, _} = GenServer.call(session, {:mcp_request, request, %{}})
      assert_receive {:tool_call_stop, %{tool: "always_fails", is_error: true}}, 500
    end

    test "is_error is true when the tool is not found (protocol-level error)", %{session: session} do
      request = build_request("tools/call", %{"name" => "nonexistent_tool"}, 3)

      assert {:ok, _} = GenServer.call(session, {:mcp_request, request, %{}})
      assert_receive {:tool_call_stop, %{tool: "nonexistent_tool", is_error: true}}, 500
    end
  end

  describe "tool_call telemetry opt-in payload capture" do
    setup do
      original_config = Application.fetch_env(:anubis_mcp, :telemetry_capture_tool_payload)

      on_exit(fn ->
        case original_config do
          {:ok, value} -> Application.put_env(:anubis_mcp, :telemetry_capture_tool_payload, value)
          :error -> Application.delete_env(:anubis_mcp, :telemetry_capture_tool_payload)
        end
      end)

      test_pid = self()
      handler_id = "test-tool-call-payload-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler_id,
        [
          [:anubis_mcp, :server, :tool_call, :start],
          [:anubis_mcp, :server, :tool_call, :stop]
        ],
        fn
          [:anubis_mcp, :server, :tool_call, :start], _m, meta, _c -> send(test_pid, {:tool_call_start, meta})
          [:anubis_mcp, :server, :tool_call, :stop], _m, meta, _c -> send(test_pid, {:tool_call_stop, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      transport_name = Registry.transport_name(TasksStubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name}, id: :payload_transport)
      task_sup = Registry.task_supervisor_name(TasksStubServer)
      start_supervised!({Task.Supervisor, name: task_sup}, id: :payload_task_sup)

      session_id = "tool-call-payload-#{System.unique_integer([:positive])}"
      session_name = Registry.session_name(TasksStubServer, session_id)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           server_module: TasksStubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :payload_session
        )

      init_msg = init_request("2025-03-26", %{"name" => "TestClient", "version" => "1.0.0"})
      assert {:ok, _} = GenServer.call(session, {:mcp_request, init_msg, %{}})

      init_notification = build_notification("notifications/initialized", %{})
      assert :ok = GenServer.cast(session, {:mcp_notification, init_notification, %{}})

      %{session: session}
    end

    test "arguments/result are absent from span metadata when the flag is unset (default)", %{session: session} do
      Application.delete_env(:anubis_mcp, :telemetry_capture_tool_payload)

      request = build_request("tools/call", %{"name" => "no_tasks", "arguments" => %{"x" => 1}}, 1)

      assert {:ok, _} = GenServer.call(session, {:mcp_request, request, %{}})

      assert_receive {:tool_call_start, start_meta}, 500
      refute Map.has_key?(start_meta, :arguments)

      assert_receive {:tool_call_stop, stop_meta}, 500
      refute Map.has_key?(stop_meta, :result)
    end

    test "arguments/result are present in span metadata when the flag is enabled", %{session: session} do
      Application.put_env(:anubis_mcp, :telemetry_capture_tool_payload, true)

      request = build_request("tools/call", %{"name" => "no_tasks", "arguments" => %{"x" => 1}}, 2)

      assert {:ok, _} = GenServer.call(session, {:mcp_request, request, %{}})

      assert_receive {:tool_call_start, %{tool: "no_tasks", arguments: %{"x" => 1}}}, 500
      assert_receive {:tool_call_stop, %{tool: "no_tasks", is_error: false, result: _result}}, 500
    end
  end

  describe "terminate/2 on supervisor-initiated stop" do
    defp start_supervised_session(server_module, session_id) do
      transport_name = Registry.transport_name(server_module, StubTransport)
      start_supervised!({StubTransport, name: transport_name}, id: :"transport_#{session_id}")

      task_sup = Registry.task_supervisor_name(server_module)
      start_supervised!({Task.Supervisor, name: task_sup}, id: :"task_sup_#{session_id}")

      session_sup = :"session_sup_#{session_id}"

      start_supervised!(
        {DynamicSupervisor, name: session_sup, strategy: :one_for_one},
        id: :"dynsup_#{session_id}"
      )

      session_name = Registry.session_name(server_module, session_id)

      {:ok, pid} =
        DynamicSupervisor.start_child(
          session_sup,
          {Session,
           [
             session_id: session_id,
             server_module: server_module,
             name: session_name,
             transport: [layer: StubTransport, name: transport_name],
             task_supervisor: task_sup
           ]}
        )

      {session_sup, pid}
    end

    test "host terminate/2 fires when session is stopped via supervisor" do
      test_pid = self()
      handler_id = "test-term-host-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:test, :session, :closed],
        fn _e, _m, meta, _c -> send(test_pid, {:host_terminated, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      session_id = "term-host-#{System.unique_integer([:positive])}"
      {session_sup, pid} = start_supervised_session(StubTerminateServer, session_id)

      assert Process.alive?(pid)
      :ok = DynamicSupervisor.terminate_child(session_sup, pid)

      assert_receive {:host_terminated, %{reason: :shutdown}}, 500
      refute Process.alive?(pid)
    end

    test "library :terminate telemetry fires when session is stopped via supervisor" do
      test_pid = self()
      handler_id = "test-term-lib-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:anubis_mcp, :server, :terminate],
        fn _e, _m, meta, _c -> send(test_pid, {:lib_terminate, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      session_id = "term-lib-#{System.unique_integer([:positive])}"
      {session_sup, pid} = start_supervised_session(StubTerminateServer, session_id)

      :ok = DynamicSupervisor.terminate_child(session_sup, pid)

      assert_receive {:lib_terminate, %{session_id: ^session_id}}, 500
    end
  end

  describe "pre_initialized option" do
    setup do
      transport_name = Registry.transport_name(StubServer, StubTransport)
      start_supervised!({StubTransport, name: transport_name})
      task_sup = Registry.task_supervisor_name(StubServer)
      start_supervised!({Task.Supervisor, name: task_sup})
      %{transport_name: transport_name, task_sup: task_sup}
    end

    test "accepts requests without the initialize handshake when pre_initialized: true", %{
      transport_name: transport_name,
      task_sup: task_sup
    } do
      session_name = Registry.session_name(StubServer, "pre-init-session")

      session =
        start_supervised!(
          {Session,
           session_id: "pre-init-session",
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup,
           pre_initialized: true},
          id: :pre_init_session
        )

      request = build_request("tools/list", %{}, 1)

      assert {:ok, encoded} = GenServer.call(session, {:mcp_request, request, %{}})
      assert {:ok, [decoded]} = Message.decode(encoded)
      refute Map.has_key?(decoded, "error")
    end

    test "rejects requests by default (pre_initialized: false) before the handshake", %{
      transport_name: transport_name,
      task_sup: task_sup
    } do
      session_name = Registry.session_name(StubServer, "default-not-init-session")

      session =
        start_supervised!(
          {Session,
           session_id: "default-not-init-session",
           server_module: StubServer,
           name: session_name,
           transport: [layer: StubTransport, name: transport_name],
           task_supervisor: task_sup},
          id: :default_not_init_session
        )

      request = build_request("tools/list", %{}, 1)

      assert {:ok, encoded} = GenServer.call(session, {:mcp_request, request, %{}})
      assert {:ok, [decoded]} = Message.decode(encoded)
      assert decoded["error"]["data"]["message"] == "Server not initialized"
    end
  end

  describe "version-aware dispatch" do
    test "rejects requests for methods the negotiated version does not model" do
      %{server: session} = initialized_server(%{protocol_version: "2025-03-26"})

      elicitation =
        build_request(
          "elicitation/create",
          %{
            "message" => "Name?",
            "requestedSchema" => %{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}}
          },
          "req-version-gated"
        )

      assert {:ok, encoded} = GenServer.call(session, {:mcp_request, elicitation, %{}})
      assert {:ok, [decoded]} = Message.decode(encoded)
      assert decoded["error"]["code"] == -32_601

      tools_list = build_request("tools/list", %{}, "req-still-dispatched")

      assert {:ok, encoded} = GenServer.call(session, {:mcp_request, tools_list, %{}})
      assert {:ok, [decoded]} = Message.decode(encoded)
      assert [%{"name" => "greet"}] = decoded["result"]["tools"]
    end

    test "drops notifications the negotiated version does not model" do
      %{server: session} = initialized_server(%{protocol_version: "2025-03-26"})

      notification =
        build_notification("notifications/tasks/status", %{
          "taskId" => "t-1",
          "status" => "working",
          "createdAt" => "2026-07-29T00:00:00Z",
          "lastUpdatedAt" => "2026-07-29T00:00:00Z"
        })

      assert :ok = GenServer.cast(session, {:mcp_notification, notification, %{}})
      assert Process.alive?(session)
      assert :sys.get_state(session).initialized
    end

    test "initialize response shapes capabilities to the negotiated version" do
      session = start_tasks_capable_session("shape-excluded-session")

      request = init_request("2025-06-18", %{"name" => "TestClient", "version" => "1.0.0"})
      assert {:ok, encoded} = GenServer.call(session, {:mcp_request, request, %{}})
      assert {:ok, [decoded]} = Message.decode(encoded)

      assert decoded["result"]["protocolVersion"] == "2025-06-18"
      assert Map.has_key?(decoded["result"]["capabilities"], "tools")
      refute Map.has_key?(decoded["result"]["capabilities"], "tasks")
    end

    test "initialize response keeps capabilities the negotiated version models" do
      session = start_tasks_capable_session("shape-included-session")

      request = init_request("2025-11-25", %{"name" => "TestClient", "version" => "1.0.0"})
      assert {:ok, encoded} = GenServer.call(session, {:mcp_request, request, %{}})
      assert {:ok, [decoded]} = Message.decode(encoded)

      assert decoded["result"]["protocolVersion"] == "2025-11-25"
      assert Map.has_key?(decoded["result"]["capabilities"], "tasks")
    end
  end

  defp start_tasks_capable_session(session_id) do
    transport_name = Registry.transport_name(TasksStubServer, StubTransport)
    start_supervised!({StubTransport, name: transport_name})

    task_sup = Registry.task_supervisor_name(TasksStubServer)
    start_supervised!({Task.Supervisor, name: task_sup})

    task_store_name = Registry.task_store_name(TasksStubServer)
    start_supervised!({Local, name: task_store_name})

    session_name = Registry.session_name(TasksStubServer, session_id)

    start_supervised!(
      {Session,
       session_id: session_id,
       server_module: TasksStubServer,
       name: session_name,
       transport: [layer: StubTransport, name: transport_name],
       task_supervisor: task_sup,
       task_store: [adapter: Local, name: task_store_name]}
    )
  end
end
