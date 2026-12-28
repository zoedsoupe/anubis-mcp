defmodule Anubis.Client.StatelessE2ETest do
  use Anubis.MCP.Case, async: false

  # End-to-end over real HTTP: the client transport posts to a Plug.Cowboy
  # server running the real Streamable HTTP Plug, so the stateless headers are
  # validated for real by the stateless binding (pattern from the
  # authorization tests' Plug.Cowboy usage).

  alias Anubis.Server.Transport.StreamableHTTP.Plug, as: StreamableHTTPPlug

  defmodule GreetTool do
    @moduledoc false

    use Anubis.Server.Component, type: :tool

    alias Anubis.Server.Response

    schema do
      field :name, :string, required: true
    end

    @impl true
    def execute(%{name: name}, frame), do: {:reply, Response.text(Response.tool(), "Hello #{name}!"), frame}
  end

  defmodule DualEraServer do
    @moduledoc false

    use Anubis.Server,
      name: "stateless-e2e-dual",
      version: "1.0.0",
      capabilities: [:tools],
      protocol_versions: ["2026-07-28", "2025-11-25"]

    component(GreetTool, name: "greet")
  end

  defmodule LegacyOnlyServer do
    @moduledoc false

    use Anubis.Server,
      name: "stateless-e2e-legacy",
      version: "1.0.0",
      capabilities: [:tools],
      protocol_versions: ["2025-11-25"]

    component(GreetTool, name: "greet")
  end

  setup context do
    server = context[:server] || DualEraServer

    start_supervised!({server, transport: {:streamable_http, []}})

    ref = make_ref()

    start_supervised!(
      {Plug.Cowboy, scheme: :http, plug: {StreamableHTTPPlug, server: server}, options: [port: 0, ref: ref]}
    )

    url = "http://localhost:#{:ranch.get_port(ref)}/mcp"
    client_name = context[:client_name] || __MODULE__.Client

    {:ok, supervisor} =
      Anubis.Client.start_link(
        name: client_name,
        transport: {:streamable_http, base_url: url, transport_opts: [protocols: [:http1]]},
        client_info: %{"name" => "E2EClient", "version" => "1.0.0"},
        capabilities: %{}
      )

    %{client: client_name, supervisor: supervisor, url: url}
  end

  @tag timeout: 15_000
  test "auto-detects the stateless era against a dual-era server", %{client: client} do
    assert :ok = Anubis.Client.await_ready(client, timeout: 10_000)
    assert Anubis.Client.get_era(client) == :stateless

    assert {:ok, response} = Anubis.Client.list_tools(client)
    assert %{"greet" => _} = Map.new(response.result["tools"], &{&1["name"], &1})

    assert {:ok, response} = Anubis.Client.call_tool(client, "greet", %{"name" => "Zoey"})
    assert [%{"type" => "text", "text" => "Hello Zoey!"}] = response.result["content"]

    # the stateless era has no session: no initialize ever ran, no id was minted
    transport_name = Module.concat(client, "Transport")
    state = :sys.get_state(transport_name)
    assert is_nil(state.session_id)
  end

  @tag timeout: 15_000, server: LegacyOnlyServer, client_name: __MODULE__.LegacyClient
  test "falls back to initialize against a legacy-only server", %{client: client} do
    assert :ok = Anubis.Client.await_ready(client, timeout: 10_000)
    assert Anubis.Client.get_era(client) == :legacy

    assert {:ok, response} = Anubis.Client.list_tools(client)
    assert %{"greet" => _} = Map.new(response.result["tools"], &{&1["name"], &1})
  end

  @tag timeout: 15_000, client_name: __MODULE__.RestartClient
  test "a task supervisor crash restarts the client and its transport", %{client: client} do
    assert :ok = Anubis.Client.await_ready(client, timeout: 10_000)
    transport = Module.concat(client, "Transport")
    old_client = Process.whereis(client)
    old_transport = Process.whereis(transport)

    transport
    |> read_task_supervisor()
    |> Process.exit(:kill)

    new_client = await_new_pid(client, old_client)
    assert is_pid(new_client)
    assert :ok = Anubis.Client.await_ready(client, timeout: 10_000)
    refute Process.whereis(transport) == old_transport
    assert {:ok, _response} = Anubis.Client.list_tools(client)
  end

  @tag timeout: 15_000, client_name: __MODULE__.GiveUpClient
  test "four task supervisor crashes in five seconds stop the client supervisor", %{
    client: client,
    supervisor: supervisor
  } do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(supervisor)
    transport = Module.concat(client, "Transport")

    Enum.reduce(1..4, nil, fn _n, killed -> kill_restarted(transport, killed) end)

    assert_receive {:DOWN, ^monitor, :process, ^supervisor, :shutdown}, 5000
  end

  @tag timeout: 15_000, client_name: __MODULE__.UnusedClient
  test "starts a client and its transport named through a Registry", %{url: url} do
    registry = __MODULE__.Registry
    start_supervised!({Registry, keys: :unique, name: registry})

    {:ok, _supervisor} =
      Anubis.Client.start_link(
        name: {:via, Registry, {registry, {:client, "user-1"}}},
        transport_name: {:via, Registry, {registry, {:transport, "user-1"}}},
        transport: {:streamable_http, base_url: url, transport_opts: [protocols: [:http1]]},
        client_info: %{"name" => "E2EClient", "version" => "1.0.0"},
        capabilities: %{}
      )

    client = {:via, Registry, {registry, {:client, "user-1"}}}
    assert :ok = Anubis.Client.await_ready(client, timeout: 10_000)
    assert {:ok, _response} = Anubis.Client.list_tools(client)
  end

  defp kill_restarted(transport, killed) do
    pid = await_new_pid(transport, killed)

    transport
    |> read_task_supervisor()
    |> Process.exit(:kill)

    pid
  end

  defp read_task_supervisor(transport) do
    %{task_supervisor: task_supervisor} = :sys.get_state(transport)
    task_supervisor
  end

  defp await_new_pid(name, old_pid) do
    Enum.reduce_while(1..100, nil, fn _n, _pid ->
      name
      |> Process.whereis()
      |> take_new_pid(old_pid)
    end)
  end

  defp take_new_pid(pid, old_pid) when is_pid(pid) and pid != old_pid, do: {:halt, pid}

  defp take_new_pid(_pid, _old_pid) do
    Process.sleep(10)
    {:cont, nil}
  end
end
