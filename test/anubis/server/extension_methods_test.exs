defmodule Anubis.Server.ExtensionMethodsTest do
  use Anubis.MCP.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Anubis.MCP.Error
  alias Anubis.MCP.Message
  alias Anubis.Protocol.V2025_11_25
  alias Anubis.Protocol.V2026_07_28
  alias Anubis.Server.Authorization
  alias Anubis.Server.Frame
  alias Anubis.Server.Handlers
  alias Anubis.Server.Registry
  alias Anubis.Server.Supervisor, as: ServerSupervisor
  alias Anubis.Server.Transport.StreamableHTTP
  alias Anubis.Server.Transport.StreamableHTTP.Plug, as: StreamableHTTPPlug

  @moduletag capture_log: true

  doctest Message, only: [validate_message: 3]

  @version "2026-07-28"
  @client_info %{"name" => "ExtensionProbe", "version" => "1.0.0"}
  @skills "io.modelcontextprotocol/skills"

  defmodule SkillsServer do
    @moduledoc false

    use Anubis.Server,
      name: "skills-server",
      version: "1.0.0",
      capabilities: [:tools, extensions: %{"io.modelcontextprotocol/skills" => %{}}],
      protocol_versions: ["2026-07-28", "2025-11-25"],
      extension_methods: ["skills/list", "skills/get", "skills/unhandled", "tasks/inspect", "tools/inspect"]

    @impl true
    def handle_request(%{"method" => "skills/list"} = request, frame) do
      auth = Frame.authorization(frame) || %{}

      {:reply,
       %{
         "skills" => [%{"name" => "echo"}],
         "seen" => %{
           "cursor" => get_in(request, ["params", "cursor"]),
           "user" => frame.assigns[:user],
           "subject" => auth[:sub],
           "protocolVersion" => frame.context.protocol_version
         }
       }, frame}
    end

    def handle_request(%{"method" => method}, frame) when method in ["tasks/inspect", "tools/inspect"] do
      {:reply, %{"inspected" => method}, frame}
    end

    def handle_request(%{"method" => "skills/get", "params" => %{"name" => name}}, frame) do
      {:error, Error.protocol(:invalid_params, %{message: "Unknown skill #{name}"}), frame}
    end
  end

  defmodule PlainServer do
    @moduledoc false
    use Anubis.Server, name: "plain-server", version: "1.0.0", capabilities: [:tools]
  end

  setup context do
    server = SkillsServer

    task_sup = Registry.task_supervisor_name(server)
    start_supervised!({Task.Supervisor, name: task_sup})

    stub_transport = Registry.transport_name(server, StubTransport)
    start_supervised!({StubTransport, name: stub_transport})

    registry_name = Registry.registry_name(server)
    start_supervised!({Registry.Local, name: registry_name})
    start_supervised!({Elixir.Registry, keys: :unique, name: Registry.naming_registry_name(registry_name)})

    session_sup = Registry.session_supervisor_name(server)
    start_supervised!({DynamicSupervisor, name: session_sup, strategy: :one_for_one})

    :persistent_term.put({ServerSupervisor, server, :session_config}, %{
      server_module: server,
      registry_mod: Registry.Local,
      transport: [layer: StubTransport, name: stub_transport],
      session_idle_timeout: nil,
      timeout: 30_000,
      task_supervisor: task_sup
    })

    if context[:authorization] do
      config =
        Authorization.parse_config!(
          authorization_servers: ["https://auth.example.com"],
          resource: "https://api.example.com",
          validator: {MockTokenValidator, []}
        )

      :persistent_term.put({ServerSupervisor, server, :authorization_config}, config)
    end

    on_exit(fn ->
      :persistent_term.erase({ServerSupervisor, server, :session_config})
      :persistent_term.erase({ServerSupervisor, server, :authorization_config})
    end)

    http_transport = Registry.transport_name(server, :streamable_http)
    start_supervised!({StreamableHTTP, server: server, name: http_transport, task_supervisor: task_sup})

    %{opts: StreamableHTTPPlug.init(server: server)}
  end

  describe "declaring extension methods" do
    test "the use option defines extension_methods/0" do
      methods = ["skills/list", "skills/get", "skills/unhandled", "tasks/inspect", "tools/inspect"]
      assert SkillsServer.extension_methods() == methods
      assert Handlers.extension_methods(SkillsServer) == methods
    end

    test "a server that declares none has none" do
      assert PlainServer.extension_methods() == []
      assert Handlers.extension_methods(PlainServer) == []
      assert Handlers.extension_methods(self()) == []
    end

    test "use Anubis.Server refuses a protocol method at compile time" do
      source = """
      defmodule Anubis.Server.ExtensionMethodsTest.ShadowingServer do
        use Anubis.Server, name: "shadowing", version: "1.0.0", extension_methods: ["tools/call"]
      end
      """

      assert_raise ArgumentError, ~r/methods the protocol defines: \["tools\/call"\]/, fn ->
        Code.compile_string(source)
      end
    end

    test "an explicit extension_methods/0 is validated too" do
      source = """
      defmodule Anubis.Server.ExtensionMethodsTest.ExplicitShadowingServer do
        use Anubis.Server, name: "explicit", version: "1.0.0"

        @impl Anubis.Server
        def extension_methods, do: ["tools/call"]
      end
      """

      assert_raise ArgumentError, ~r/methods the protocol defines: \["tools\/call"\]/, fn ->
        Code.compile_string(source)
      end
    end

    test "a method the protocol defines cannot be declared" do
      for method <- ["tools/list", "initialize", "server/discover", "resources/subscribe"] do
        assert_raise ArgumentError, ~r/methods the protocol defines/, fn ->
          Anubis.Server.validate_extension_methods!(__MODULE__, ["skills/list", method])
        end
      end
    end

    test "a notification the protocol defines cannot be declared" do
      for method <- ["notifications/initialized", "notifications/cancelled"] do
        assert_raise ArgumentError, ~r/methods the protocol defines/, fn ->
          Anubis.Server.validate_extension_methods!(__MODULE__, ["skills/list", method])
        end
      end
    end

    test "methods starting with the JSON-RPC reserved rpc. prefix cannot be declared" do
      for method <- ["rpc.discover", "rpc."] do
        assert_raise ArgumentError, ~r/reserved prefix "rpc\."/, fn ->
          Anubis.Server.validate_extension_methods!(__MODULE__, ["skills/list", method])
        end
      end

      assert ["skills/rpc.list"] = Anubis.Server.validate_extension_methods!(__MODULE__, ["skills/rpc.list"])
    end

    test "methods must be non-empty strings" do
      for methods <- [[:skills_list], [""], "skills/list"] do
        assert_raise ArgumentError, ~r/list of non-empty strings/, fn ->
          Anubis.Server.validate_extension_methods!(__MODULE__, methods)
        end
      end
    end
  end

  describe "Message validation" do
    test "an undeclared method is still method_not_found in both eras" do
      assert {:error, :method_not_found} = Message.validate_message(legacy_request("skills/list"), V2025_11_25, [])
      assert {:error, :method_not_found} = Message.validate_message(stateless_request("skills/list"), V2026_07_28, [])

      assert {:error, :method_not_found} =
               Message.validate_message(legacy_request("skills/other"), V2025_11_25, extension_methods: ["skills/list"])
    end

    test "a declared method is admitted with its params as sent" do
      request = legacy_request("skills/get", %{"name" => "echo", "extra" => %{"deep" => [1, 2]}})
      assert {:ok, ^request} = Message.validate_message(request, V2025_11_25, extension_methods: ["skills/get"])

      request = stateless_request("skills/get", %{"name" => "echo"})
      assert {:ok, ^request} = Message.validate_message(request, V2026_07_28, extension_methods: ["skills/get"])
    end

    test "a declared method still needs a valid envelope and, when stateless, the request _meta" do
      opts = [extension_methods: ["skills/list"]]

      assert {:error, :invalid_request} =
               Message.validate_message(%{legacy_request("skills/list") | "id" => 1.5}, V2025_11_25, opts)

      assert {:error, :invalid_request} =
               Message.validate_message(legacy_request("skills/list", %{"cursor" => "a"}), V2026_07_28, opts)
    end

    test "notifications are not extension requests" do
      notification = %{"jsonrpc" => "2.0", "method" => "skills/list", "params" => %{}}

      assert {:error, :method_not_found} =
               Message.validate_message(notification, V2025_11_25, extension_methods: ["skills/list"])
    end

    test "standard methods validate exactly as before" do
      opts = [extension_methods: ["skills/list"]]

      for request <- [
            legacy_request("tools/list", %{"cursor" => "a"}),
            legacy_request("tools/call", %{"name" => 1}),
            stateless_request("tools/list"),
            legacy_request("tools/list")
          ],
          protocol_module <- [V2025_11_25, V2026_07_28] do
        assert Message.validate_message(request, protocol_module, opts) ==
                 Message.validate_message(request, protocol_module)
      end
    end

    test "decode/2 admits declared methods per message, as STDIO reads them" do
      line = JSON.encode!(stateless_request("skills/list", %{"cursor" => "c"})) <> "\n"

      assert {:error, :method_not_found} = Message.decode(line)
      assert {:ok, [%{"params" => %{"cursor" => "c"}}]} = Message.decode(line, extension_methods: ["skills/list"])
    end
  end

  describe "stateless era over Streamable HTTP" do
    test "a declared method reaches handle_request/2 with the request's assigns", %{opts: opts} do
      conn = post_stateless(opts, "skills/list", %{"cursor" => "abc"}, assigns: [user: "alice"])

      assert conn.status == 200
      assert get_resp_header(conn, "mcp-session-id") == []
      assert %{"id" => 1, "result" => result} = JSON.decode!(conn.resp_body)
      assert result["skills"] == [%{"name" => "echo"}]
      assert result["seen"] == %{"cursor" => "abc", "user" => "alice", "subject" => nil, "protocolVersion" => @version}
      assert result["resultType"] == "complete"
      assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "skills-server"
    end

    test "a declared method under a modeled prefix reaches handle_request/2", %{opts: opts} do
      for method <- ["tasks/inspect", "tools/inspect"] do
        conn = post_stateless(opts, method)

        assert conn.status == 200
        assert %{"id" => 1, "result" => %{"inspected" => ^method}} = JSON.decode!(conn.resp_body)
      end
    end

    test "a handler error is a JSON-RPC error", %{opts: opts} do
      conn = post_stateless(opts, "skills/get", %{"name" => "missing"})

      assert conn.status == 200
      assert %{"id" => 1, "error" => error} = JSON.decode!(conn.resp_body)
      assert error["code"] == -32_602
      assert inspect(error) =~ "Unknown skill missing"
    end

    test "a declared method the handler does not match is -32601", %{opts: opts} do
      conn = post_stateless(opts, "skills/unhandled")

      assert conn.status == 404
      assert %{"id" => 1, "error" => %{"code" => -32_601}} = JSON.decode!(conn.resp_body)
    end

    test "an undeclared method is still a 404 with -32601", %{opts: opts} do
      conn = post_stateless(opts, "skills/other")

      assert conn.status == 404
      assert %{"id" => 1, "error" => %{"code" => -32_601}} = JSON.decode!(conn.resp_body)
    end

    test "requires Mcp-Method, matching the body", %{opts: opts} do
      conn = post_stateless(opts, "skills/list", %{}, headers: [])
      assert_header_mismatch(conn, "mcp-method")

      conn = post_stateless(opts, "skills/list", %{}, headers: [{"mcp-method", "skills/get"}])
      assert_header_mismatch(conn, "mcp-method")
    end

    test "requires the request _meta", %{opts: opts} do
      body = %{"jsonrpc" => "2.0", "id" => 4, "method" => "skills/list", "params" => %{}}
      conn = body |> JSON.encode!() |> stateless_conn([{"mcp-method", "skills/list"}]) |> StreamableHTTPPlug.call(opts)

      assert conn.status == 400
      assert %{"id" => 4, "error" => %{"code" => -32_602}} = JSON.decode!(conn.resp_body)
    end

    test "requires MCP-Protocol-Version to match the body", %{opts: opts} do
      meta = %{meta() | "io.modelcontextprotocol/protocolVersion" => "2099-01-01"}
      body = %{"jsonrpc" => "2.0", "id" => 5, "method" => "skills/list", "params" => %{"_meta" => meta}}
      conn = body |> JSON.encode!() |> stateless_conn([{"mcp-method", "skills/list"}]) |> StreamableHTTPPlug.call(opts)

      assert_header_mismatch(conn, "MCP-Protocol-Version")
    end

    test "standard methods are unaffected", %{opts: opts} do
      conn = post_stateless(opts, "server/discover")
      result = JSON.decode!(conn.resp_body)["result"]

      assert conn.status == 200
      assert result["capabilities"]["extensions"] == %{@skills => %{}}

      conn = post_stateless(opts, "tools/list")
      assert conn.status == 200
      assert JSON.decode!(conn.resp_body)["result"]["tools"] == []
    end
  end

  describe "session era over Streamable HTTP" do
    test "a declared method reaches handle_request/2 on an initialized session", %{opts: opts} do
      session_id = initialize(opts)

      conn = post_legacy(opts, session_id, "skills/list", %{"cursor" => "xyz"}, assigns: [user: "bob"])

      assert conn.status == 200
      assert %{"id" => 2, "result" => result} = JSON.decode!(conn.resp_body)
      assert result["skills"] == [%{"name" => "echo"}]
      assert result["seen"]["cursor"] == "xyz"
      assert result["seen"]["user"] == "bob"
      refute Map.has_key?(result, "resultType")
    end

    test "a declared method under a modeled prefix reaches handle_request/2", %{opts: opts} do
      session_id = initialize(opts)

      for method <- ["tasks/inspect", "tools/inspect"] do
        conn = post_legacy(opts, session_id, method, %{})

        assert conn.status == 200
        assert %{"id" => 2, "result" => %{"inspected" => ^method}} = JSON.decode!(conn.resp_body)
      end

      conn = post_legacy(opts, session_id, "tools/list", %{})
      assert %{"id" => 2, "result" => %{"tools" => []}} = JSON.decode!(conn.resp_body)
    end

    test "a handler error is a JSON-RPC error", %{opts: opts} do
      session_id = initialize(opts)

      conn = post_legacy(opts, session_id, "skills/get", %{"name" => "missing"})

      assert %{"id" => 2, "error" => %{"code" => -32_602}} = JSON.decode!(conn.resp_body)
    end

    test "a declared method needs an initialized session, like any request", %{opts: opts} do
      conn = post_legacy(opts, "unknown-session", "skills/list", %{})

      assert conn.status == 404
      assert %{"error" => %{"code" => -32_600} = error} = JSON.decode!(conn.resp_body)
      assert inspect(error) =~ "Session not found"
    end

    test "an undeclared method is still -32601", %{opts: opts} do
      session_id = initialize(opts)

      conn = post_legacy(opts, session_id, "skills/other", %{})

      assert %{"id" => 2, "error" => %{"code" => -32_601}} = JSON.decode!(conn.resp_body)
    end

    test "a standard method is unaffected", %{opts: opts} do
      session_id = initialize(opts)

      conn = post_legacy(opts, session_id, "tools/list", %{})

      assert %{"id" => 2, "result" => %{"tools" => []}} = JSON.decode!(conn.resp_body)
    end
  end

  describe "with authorization configured" do
    @describetag authorization: true

    test "a session-era extension request without a token is refused", %{opts: opts} do
      conn =
        :post
        |> conn("/", JSON.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "skills/list"}))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("accept", "application/json")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 401
    end

    test "an extension request without a token is refused before dispatch", %{opts: opts} do
      conn = post_stateless(opts, "skills/list")

      assert conn.status == 401
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ "Bearer"
    end

    test "an extension request with a valid token carries its claims to the handler", %{opts: opts} do
      conn = post_stateless(opts, "skills/list", %{}, headers: [{"authorization", "Bearer good-token"}])

      assert conn.status == 200
      assert JSON.decode!(conn.resp_body)["result"]["seen"]["subject"] == "test-user"
    end
  end

  defp legacy_request(method, params \\ %{}) do
    %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
  end

  defp stateless_request(method, params \\ %{}) do
    legacy_request(method, Map.put(params, "_meta", meta()))
  end

  defp meta do
    %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{},
      "io.modelcontextprotocol/clientInfo" => @client_info
    }
  end

  defp post_stateless(opts, method, params \\ %{}, call_opts \\ []) do
    headers = Keyword.get(call_opts, :headers, [{"mcp-method", method}])
    headers = if List.keymember?(headers, "authorization", 0), do: [{"mcp-method", method} | headers], else: headers

    method
    |> stateless_request(params)
    |> JSON.encode!()
    |> stateless_conn(headers)
    |> merge_assigns(Keyword.get(call_opts, :assigns, []))
    |> StreamableHTTPPlug.call(opts)
  end

  defp stateless_conn(body, headers) do
    conn =
      :post
      |> conn("/", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", @version)

    Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
  end

  defp initialize(opts) do
    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-11-25", "clientInfo" => @client_info, "capabilities" => %{}}
      })

    conn =
      :post
      |> conn("/", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> StreamableHTTPPlug.call(opts)

    assert conn.status == 200
    [session_id] = get_resp_header(conn, "mcp-session-id")
    session_id
  end

  defp post_legacy(opts, session_id, method, params, call_opts \\ []) do
    body = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => method, "params" => params})

    :post
    |> conn("/", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json")
    |> put_req_header("mcp-protocol-version", "2025-11-25")
    |> put_req_header("mcp-session-id", session_id)
    |> merge_assigns(Keyword.get(call_opts, :assigns, []))
    |> StreamableHTTPPlug.call(opts)
  end

  defp assert_header_mismatch(conn, header) do
    assert conn.status == 400
    error = JSON.decode!(conn.resp_body)["error"]
    assert error["code"] == -32_020
    assert inspect(error) =~ header
  end
end
