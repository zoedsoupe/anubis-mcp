# Recipes

Focused patterns for problems that show up once a server leaves the prototype stage. Each recipe stands alone.

## Per-session state from request headers

For HTTP transports, `frame.context.headers` carries the request headers of the initialize call. Use `init/2` to resolve them into assigns once, instead of on every tool call:

```elixir
defmodule MyApp.Server do
  use Anubis.Server,
    name: "my-app",
    version: "1.0.0",
    capabilities: [:tools]

  component MyApp.SecureTool

  @impl true
  def init(_client_info, frame) do
    tenant =
      frame.context.headers
      |> Map.get("x-tenant-id")
      |> MyApp.Tenants.get()

    {:ok, assign(frame, tenant: tenant)}
  end
end
```

Tools then scope their work to `frame.assigns.tenant`. For real authentication use OAuth bearer tokens, which Anubis validates for you before any callback runs; see [Authorization](authorization.md). If you need to reject unauthenticated requests outright with a simpler scheme such as a static API key, do it in front of the MCP plug, where you can still control the HTTP response:

```elixir
# lib/my_app_web/plugs/require_api_key.ex
defmodule MyAppWeb.Plugs.RequireApiKey do
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    with [key] <- get_req_header(conn, "x-api-key"),
         :ok <- MyApp.Auth.verify_api_key(key) do
      conn
    else
      _ -> conn |> send_resp(401, "unauthorized") |> halt()
    end
  end
end

# router
pipeline :mcp do
  plug MyAppWeb.Plugs.RequireApiKey
end

scope "/mcp" do
  pipe_through :mcp
  forward "/", Anubis.Server.Transport.StreamableHTTP.Plug, server: MyApp.Server
end
```

## Safe file access

When a tool reads files on behalf of a model, constrain the reachable paths and treat the check as a trust boundary. Expand the path before comparing, so `../` traversal cannot escape:

```elixir
defmodule MyApp.FileReader do
  @moduledoc "Read files from the project's data directory"

  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response

  @allowed_root Path.expand("priv/data")

  schema do
    field :path, :string, required: true
  end

  @impl true
  def execute(%{path: path}, frame) do
    expanded = Path.expand(path, @allowed_root)

    with :ok <- validate_within_root(expanded),
         {:ok, content} <- File.read(expanded) do
      {:reply, Response.text(Response.tool(), content), frame}
    else
      {:error, :outside_root} ->
        {:reply, Response.error(Response.tool(), "path outside allowed directory"), frame}

      {:error, reason} ->
        {:reply, Response.error(Response.tool(), "read failed: #{inspect(reason)}"), frame}
    end
  end

  defp validate_within_root(path) do
    if String.starts_with?(path, @allowed_root <> "/"),
      do: :ok,
      else: {:error, :outside_root}
  end
end
```

## Constrained database queries

Never accept raw SQL or arbitrary field names from a model. Let the schema enumerate what is queryable, and keep the mapping from schema values to query fragments in your own code:

```elixir
defmodule MyApp.OrderLookup do
  @moduledoc "Look up recent orders, optionally filtered by status"

  use Anubis.Server.Component, type: :tool

  import Ecto.Query

  alias Anubis.Server.Response

  schema do
    field :status, :enum, values: ["pending", "shipped", "delivered"]
    field :limit, :integer, min: 1, max: 100, default: 20
  end

  @impl true
  def execute(params, frame) do
    orders =
      MyApp.Order
      |> maybe_by_status(params[:status])
      |> limit(^params.limit)
      |> where(tenant_id: ^frame.assigns.tenant.id)
      |> MyApp.Repo.all()
      |> Enum.map(&Map.take(&1, [:id, :status, :total_cents, :inserted_at]))

    {:reply, Response.json(Response.tool(), orders), frame}
  end

  defp maybe_by_status(query, nil), do: query
  defp maybe_by_status(query, status), do: where(query, status: ^status)
end
```

The enum bounds the filter, the `max` bounds the result size, and the explicit `Map.take/2` decides what leaves the system, so a new sensitive column never leaks by default.

## Long-running work

Tool calls are request-scoped, so work that outlives a sensible request timeout belongs in a background job. Split it into a starter tool and a status tool, and run the work under a supervisor rather than an unlinked task:

```elixir
defmodule MyApp.StartReport do
  @moduledoc "Start report generation, returns a job id to poll"

  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response

  schema do
    field :report_type, :enum, values: ["sales", "inventory"], required: true
  end

  @impl true
  def execute(%{report_type: type}, frame) do
    job_id = Ecto.UUID.generate()

    Task.Supervisor.start_child(MyApp.TaskSupervisor, fn ->
      result = MyApp.Reports.generate(type)
      MyApp.ReportStore.put(job_id, result)
    end)

    {:reply, Response.json(Response.tool(), %{job_id: job_id, status: "running"}), frame}
  end
end

defmodule MyApp.ReportStatus do
  @moduledoc "Check the status of a report job"

  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response

  schema do
    field :job_id, :string, required: true
  end

  @impl true
  def execute(%{job_id: job_id}, frame) do
    body =
      case MyApp.ReportStore.get(job_id) do
        nil -> %{status: "running"}
        {:ok, result} -> %{status: "done", result: result}
        {:error, reason} -> %{status: "failed", error: inspect(reason)}
      end

    {:reply, Response.json(Response.tool(), body), frame}
  end
end
```

If your application already runs Oban, enqueue an Oban job instead of a task and read its state in the status tool.

## Pushing updates to clients

When server data changes, notify connected clients so they refresh their view of your resources. Subscribe to your event source in `init/2` and translate events in `handle_info/2`:

```elixir
defmodule MyApp.Server do
  use Anubis.Server,
    name: "my-app",
    version: "1.0.0",
    capabilities: [:tools, {:resources, list_changed?: true}]

  component MyApp.CatalogResource

  @impl true
  def init(_client_info, frame) do
    Phoenix.PubSub.subscribe(MyApp.PubSub, "catalog")
    {:ok, frame}
  end

  @impl true
  def handle_info({:catalog_updated, _payload}, frame) do
    Notifier.resources_list_changed(frame)
    {:noreply, frame}
  end
end
```

The `list_changed?: true` option is what advertises the notification to clients; without it they will not subscribe to changes.

## Graceful degradation

Tools that call external services should decide, per failure mode, what the model can do with the answer. A cached fallback with a warning is often more useful than a bare error:

```elixir
@impl true
def execute(params, frame) do
  case MyApp.Weather.fetch(params.city) do
    {:ok, weather} ->
      {:reply, Response.json(Response.tool(), weather), frame}

    {:error, :timeout} ->
      case MyApp.Weather.cached(params.city) do
        {:ok, weather} ->
          body = Map.put(weather, :warning, "live data unavailable, serving cache")
          {:reply, Response.json(Response.tool(), body), frame}

        :miss ->
          {:reply, Response.error(Response.tool(), "weather service unavailable"), frame}
      end

    {:error, :unknown_city} ->
      {:reply, Response.error(Response.tool(), "unknown city: #{params.city}"), frame}
  end
end
```

The error strings go to the model, so make them actionable: "unknown city" invites a corrected retry, where a stack trace invites nothing.

## Interactive UIs (MCP Apps)

The [MCP Apps extension](https://modelcontextprotocol.io/extensions/apps/overview) (`io.modelcontextprotocol/ui`) lets a host render a tool result in an HTML view. Its server side is mostly `_meta`: a `ui://` resource serving `text/html;profile=mcp-app`, and a tool that points to it.

```elixir
defmodule MyApp.MCP.WeatherView do
  @moduledoc "Interactive weather dashboard"

  use Anubis.Server.Component,
    type: :resource,
    uri: "ui://weather/dashboard",
    mime_type: "text/html;profile=mcp-app"

  alias Anubis.Server.Response

  @impl true
  def read(_params, frame) do
    response =
      Response.resource()
      |> Response.text(MyApp.Weather.dashboard_html())
      |> Response.meta(%{"ui" => %{"csp" => %{"connectDomains" => ["https://api.weather.example"]}}})

    {:reply, response, frame}
  end
end

defmodule MyApp.MCP.GetWeather do
  @moduledoc "Current weather for a city"

  use Anubis.Server.Component,
    type: :tool,
    meta: %{"ui" => %{"resourceUri" => "ui://weather/dashboard"}}

  alias Anubis.Server.Response

  schema do
    field :city, :string, required: true
  end

  @impl true
  def execute(%{city: city}, frame) do
    {:reply, Response.structured(Response.tool(), MyApp.Weather.fetch!(city)), frame}
  end
end
```

Tool results still need text content for the model and for hosts without UI support; `Response.structured/2` writes it alongside `structuredContent`. Data meant only for the view goes in the result's `_meta` with `Response.meta/2`.

Hosts declare support under `capabilities.extensions`, and the server advertises its own (sent from protocol revision 2026-07-28, which added `extensions` to the server capabilities). Hosts without UI support see the tools as plain tools, and they know nothing of `visibility`, so drop the tools meant only for the view and strip the `"ui"` entry from the rest:

```elixir
defmodule MyApp.MCP.Server do
  use Anubis.Server,
    name: "weather",
    version: "1.0.0",
    capabilities: [:tools, :resources, extensions: %{"io.modelcontextprotocol/ui" => %{}}]

  alias Anubis.Server.Frame

  component MyApp.MCP.WeatherView
  component MyApp.MCP.GetWeather

  @impl Anubis.Server
  def server_tools(tools, frame) do
    if ui_host?(frame), do: tools, else: Enum.flat_map(tools, &text_only/1)
  end

  defp ui_host?(frame) do
    case Frame.client_extension(frame, "io.modelcontextprotocol/ui") do
      %{"mimeTypes" => types} when is_list(types) -> "text/html;profile=mcp-app" in types
      _ -> false
    end
  end

  defp text_only(%{meta: %{"ui" => ui} = meta} = tool) do
    if "model" in Map.get(ui, "visibility", ["model"]) do
      rest = Map.delete(meta, "ui")
      [%{tool | meta: if(rest == %{}, do: nil, else: rest)}]
    else
      []
    end
  end

  defp text_only(tool), do: [tool]
end
```

## Extension methods (Skills)

Some extensions define JSON-RPC methods of their own. The [Skills extension](https://modelcontextprotocol.io/extensions/skills/overview) (`io.modelcontextprotocol/skills`) adds `skills/list` and `skills/get`. Transports reject a method the negotiated protocol version does not model with `-32601`, so list the ones your server implements in `:extension_methods` and answer them in `handle_request/2`:

```elixir
defmodule MyApp.MCP.Server do
  use Anubis.Server,
    name: "skills",
    version: "1.0.0",
    capabilities: [:resources, extensions: %{"io.modelcontextprotocol/skills" => %{}}],
    extension_methods: ["skills/list", "skills/get"]

  alias Anubis.MCP.Error

  @cache %{"ttlMs" => 60_000, "cacheScope" => "private"}

  @impl Anubis.Server
  def handle_request(%{"method" => "skills/list"}, frame) do
    {:reply, Map.put(@cache, "skills", MyApp.Skills.list(frame.assigns.tenant)), frame}
  end

  def handle_request(%{"method" => "skills/get", "params" => %{"uri" => uri}}, frame) do
    case MyApp.Skills.fetch(frame.assigns.tenant, uri) do
      {:ok, skill} -> {:reply, Map.put(@cache, "skill", skill), frame}
      :error -> {:error, Error.protocol(:invalid_params, %{message: "Unknown skill: #{uri}"}), frame}
    end
  end
end
```

The extension needs the `resources` capability because skill files are served through `resources/read`, and `skills/get` looks a skill up by `params.uri` and returns the entry, the same map `skills/list` returns for it, under `result.skill` (here `MyApp.Skills.fetch/2` returns that entry map). Revision 2026-07-28 requires `ttlMs` and `cacheScope` on complete results, and a handler that sets them keeps them.

Requests your clauses do not match, standard methods included, keep the default routing. A declared method goes through the same transport checks as any other request: authorization, the body limits, and over stateless HTTP the `Mcp-Method` header and the request `_meta`. It reaches the handler with the usual frame, so `frame.assigns` and `Anubis.Server.Frame.authorization/1` work as they do for tools. The stateless era adds `resultType` to the result as it does for every method.

Declared methods are admitted in both protocol eras, but only revision 2026-07-28 advertises `extensions` in the server capabilities, so a legacy client has no way to discover them. The protocol does not model their `params`, so validate them in the handler. A method the protocol already defines cannot be declared, and neither can one starting with `rpc.`, which JSON-RPC reserves.

Declaring a method, or advertising the extension, does not negotiate support with the peer. Anubis admits the request either way, so your handlers, or the host application, are responsible for the fallback or the rejection when the peer lacks the extension, for example by checking `Anubis.Server.Frame.client_extension/2` as in the MCP Apps recipe above.

## MCP-level logging

Servers with the `:logging` capability can stream log messages to clients over the protocol itself, which is useful when the client is an agent that should see what happened:

```elixir
# server side, inside any callback
Notifier.log_message(frame, :info, "reindex started", %{index: "products"})
```

```elixir
# client side
Anubis.Client.set_log_level(MyApp.MCPClient, "warning")

Anubis.Client.register_log_callback(MyApp.MCPClient, fn level, data, logger ->
  MyApp.Telemetry.mcp_log(level, data, logger)
end)
```

## Tuning library logging

Anubis logs its own protocol activity through `Logger`. Adjust verbosity per event category, or switch it off:

```elixir
# config/config.exs
config :anubis_mcp, :logging,
  client_events: :info,
  server_events: :info,
  transport_events: :warning,
  protocol_messages: :debug

# disable all library logging
config :anubis_mcp, log: false
```

Unconfigured categories log at `:debug`.
