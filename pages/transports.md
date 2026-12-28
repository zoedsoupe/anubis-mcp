# Transports

MCP separates what a server offers from how the bytes move. Anubis ships two transports, STDIO and Streamable HTTP. This guide covers each from both the server and the client side.

## Choosing a transport

**STDIO** runs the server as a subprocess of the client and speaks newline-delimited JSON over standard input and output. It is the default for local tooling: editor integrations, CLI assistants, one machine, one user. There is no network listener and no authentication surface.

**Streamable HTTP** exposes the server as an HTTP endpoint. Requests arrive as POSTs and the server can push notifications over an SSE stream on the same path. Pick it whenever clients connect over the network, when multiple clients share one server, or when the server lives inside an existing web application. This is the transport the current MCP specification recommends for remote servers.

## STDIO

### Serving over STDIO

```elixir
children = [
  {MyApp.Server, transport: :stdio}
]
```

The process reads requests from stdin and writes responses to stdout. That has one practical consequence: anything else your application prints to stdout corrupts the protocol stream. Keep `Logger` output on stderr in STDIO servers:

```elixir
# config/config.exs
config :logger, :default_handler, config: [type: :standard_error]
```

A convenient way to package a STDIO server is a plain script with `Mix.install`, which any MCP client can spawn:

```bash
claude mcp add my-app -- elixir --no-halt my_app.exs
```

### Connecting over STDIO

```elixir
{Anubis.Client,
 name: MyApp.MCPClient,
 transport: {:stdio, command: "python", args: ["-m", "my_server"]},
 client_info: %{"name" => "MyApp", "version" => "1.0.0"},
 capabilities: %{}}
```

The client spawns the command as a subprocess and supervises it alongside the connection. Beyond `command` and `args` you can pass `env`, a map merged over a safe default environment, and `cwd` to set the working directory.

## Streamable HTTP

### Serving over HTTP

The server process and the HTTP endpoint are separate pieces. The server supervisor manages sessions and notification streams; a plug, `Anubis.Server.Transport.StreamableHTTP.Plug`, turns HTTP requests into protocol messages. You start the first and mount the second wherever your HTTP stack lives.

In a Phoenix application:

```elixir
# lib/my_app_web/router.ex
forward "/mcp", Anubis.Server.Transport.StreamableHTTP.Plug, server: MyApp.Server

# in your supervision tree
children = [
  MyAppWeb.Endpoint,
  {MyApp.Server, transport: :streamable_http}
]
```

In a plain `Plug.Router`:

```elixir
forward "/mcp",
  to: Anubis.Server.Transport.StreamableHTTP.Plug,
  init_opts: [server: MyApp.Server]
```

Standalone, with Bandit serving nothing but MCP:

```elixir
children = [
  {MyApp.Server, transport: :streamable_http},
  {Bandit, plug: {Anubis.Server.Transport.StreamableHTTP.Plug, server: MyApp.Server}, port: 8080}
]
```

The plug accepts a few options besides `server`:

- `:session_header` renames the session id header, which defaults to `mcp-session-id`.
- `:request_timeout` bounds each request, defaulting to 30 seconds.
- `:subscriber_metadata` takes a function from `Plug.Conn` to a map, letting you tag SSE subscribers with data derived from the request, such as a tenant id.
- `:allowed_origins` controls which `Origin` request headers are accepted. It defaults to `[:loopback]`, allowing loopback origins (`localhost`, `127.0.0.0/8` and `::1`) on any port. Production browser clients must be listed explicitly:

  ```elixir
  forward "/mcp", Anubis.Server.Transport.StreamableHTTP.Plug,
    server: MyApp.Server,
    allowed_origins: ["https://app.example.com", "https://admin.example.com:8443"]
  ```

  Requests without an `Origin` header are allowed for non-browser clients. A present invalid, `null`, malformed, repeated or disallowed origin receives `403 Forbidden` before the request is dispatched. Origin validation does not add CORS response headers; configure those separately if browsers call the endpoint cross-origin.

  `:same_origin` is available as an explicit opt-in, alone or alongside explicit origins, but it is not the default because a request Host and Origin can both be attacker-controlled during DNS rebinding. Only enable it when the plug receives a trusted scheme, Host and port, and prefer explicit origin allowlists.

  Deployments behind a TLS-terminating proxy must ensure the plug sees the external scheme, host and port (for example with `Plug.RewriteOn` or your proxy's forwarded headers), or list the browser origins explicitly.

### Sessions

Each connecting client gets its own session process, identified by the session id header the server assigns during initialization. Sessions hold the frame state described in [Building a Server](building-a-server.md) and expire after 30 minutes idle by default. Tune that with `session_idle_timeout`:

```elixir
{MyApp.Server,
 transport: :streamable_http,
 session_idle_timeout: to_timeout(minute: 10)}
```

### Stateless requests (2026-07-28)

Protocol revision 2026-07-28 drops the `initialize` handshake and the session: every request carries its protocol version, client info and capabilities in `params._meta`. Servers enable all registered versions by default, so the plug serves this era alongside the handshake versions without extra configuration:

```elixir
use Anubis.Server,
  name: "my-server",
  version: "1.0.0",
  capabilities: [:tools]
```

Set `protocol_versions: ["2025-11-25", "2025-06-18", "2025-03-26"]` to keep a server legacy-only, or provide another explicit subset. An implemented `supported_protocol_versions/0` callback takes precedence over the option. The `initialize` handshake still negotiates only legacy versions; stateless clients use `server/discover`.

The `MCP-Protocol-Version` header picks the era for each request. Without it, or with a handshake version, requests use the legacy session path. A body declaring a stateless protocol version on that path is rejected with HTTP 400 and `-32020` before the session is accessed. With `2026-07-28`:

- `Mcp-Method` must name the body's method, and `Mcp-Name` the tool, prompt or resource for `tools/call`, `prompts/get` and `resources/read`; a mismatch, or a `_meta` version different from the header, is a 400 with `-32020`.
- The request is served by a session started for it alone and stopped once it answers. `init/2` runs for it with that request's client info, and the frame does not carry over to the next request. The `[:server, :init]` and `[:server, :terminate]` telemetry events fire once per such request.
- No `mcp-session-id` is read or sent, GET and DELETE are 405, and a notification is a 202 with no body.
- A version the server does not declare is a 400 with `-32022` listing the stateless versions it serves. A server that declares none answers as before, so clients that speak both eras fall back to `initialize`.
- A request id must be a string of at most 256 bytes or a 64-bit integer (`-32600` otherwise, with no echo of it), and a `progressToken` has the same bounds (`-32602`). A body the plug decodes itself refuses integer literals longer than 64 characters.

#### JSON parsers before the MCP plug

The integer-literal limit protects decoding only when Anubis receives the raw body. A Phoenix endpoint commonly runs `Plug.Parsers` before its router; in that arrangement the JSON decoder has already converted numbers by the time Anubis receives `body_params`. Request ID and progress-token bounds still apply, but cannot undo that decoding work.

Either let the MCP plug read the raw body, or configure the earlier parser to use the same bounded decoder:

```elixir
plug Plug.Parsers,
  parsers: [:urlencoded, :multipart, :json],
  pass: ["*/*"],
  json_decoder: {Anubis.Server.Transport.StreamableHTTP.StatelessBinding, :decode_json!, []}
```

This opt-in limit applies to **every request parsed by that parser**, including non-MCP routes if the parser is shared. Use it in an MCP-specific pipeline when other routes need larger integer literals or different decoder behavior. Keep the parser's body-size and read-timeout limits as well. An oversized literal raises `Plug.Parsers.ParseError` (HTTP 400) before Anubis runs, so this path does not produce a JSON-RPC error envelope. Invalid raw bodies decoded by Anubis return `-32700`.

See [`Plug.Parsers` decoder configuration](https://hexdocs.pm/plug/Plug.Parsers.html) and [`JSON.decode/3` integer callbacks](https://hexdocs.pm/elixir/JSON.html#decode/3).

#### Tool parameters in headers

A tool can ask 2026-07-28 clients to mirror a parameter into an `Mcp-Param-{Name}` header, so that a proxy or load balancer can route on it without reading the body:

```elixir
schema do
  field :region, :string, required: true, mcp_header: "Region"
end
```

The parameter's schema then carries `"x-mcp-header": "Region"`. The name must be an HTTP token, unique regardless of case within the tool, on a string, integer or boolean parameter that is not inside a list; building the schema raises otherwise. A `tools/call` whose header is missing for an argument the body carries, disagrees with it after `=?base64?…?=` decoding, or holds characters a header value cannot, is refused with `-32020` and HTTP 400. Handshake-era and non-HTTP requests are not checked.

Headers mirror the values in the request body **before** server-side defaults or input transformations. An absent or null argument has no header; a default applied later does not require the client to invent one. Mirrored integers must be within `-(2^53 - 1)..(2^53 - 1)`, as required by the [MCP header specification](https://modelcontextprotocol.io/specification/draft/basic/transports/streamable-http#custom-headers-from-tool-parameters).

For a parameter that selects a tenant, region or other security-sensitive destination, declare it `required: true` as above and keep its routing meaning unchanged during validation. Enforce access to the selected destination in the application. Header/body agreement checks consistency at the transport boundary; it does not authorize a destination or compare the header with values later derived by application code.

#### Progress and cancellation

A client that accepts `text/event-stream` may get its answer as a stream. The response turns into SSE once the handler emits a `notifications/progress` for the request (or a `notifications/message`, when the request set a log level), or once the request outlives the transport's keepalive interval; the notifications come in order, and the JSON-RPC response ends the stream. A request answered before either happens is a single JSON object.

If the low-level `handle_request/2` callback completes with `{:noreply, frame}`, the server sends HTTP 202 with an empty body before streaming starts, or closes an already-open SSE response without a final event. It does not turn a successful no-reply completion into a JSON-RPC error.

Closing the response is how a client cancels a request in this revision, and a disconnect is only visible when the server writes. A long request therefore writes a keepalive comment every interval, and the first write that fails stops the request's session, which terminates the handler. With `keepalive: false` on the transport, or a client that accepts only JSON, a disconnect goes unnoticed until the handler returns.

#### Caching hints

The complete results of `server/discover`, `tools/list`, `prompts/list`, `resources/list`, `resources/templates/list` and `resources/read` carry `ttlMs` and `cacheScope`, as the revision requires. They default to `0` and `"private"`: stale at once, and never shared between callers. A server that knows better says so per method:

```elixir
@impl true
def cache_hints("tools/list"), do: %{ttl_ms: to_timeout(minute: 5), scope: :private}
def cache_hints(_method), do: %{ttl_ms: 0, scope: :private}
```

Use `:public` only for a result that is the same for every caller; a list filtered per user is `:private`. An input-required result carries no hints, and the result of a multi round-trip retry is always `ttlMs: 0`.

#### Subscriptions

`subscriptions/listen` answers with an SSE stream that stays open. It opens with `notifications/subscriptions/acknowledged`, naming the part of the client's filter the server honors: a list-changed flag for a capability declared with `list_changed?: true`, and a resource URI when `resources` is declared with `subscribe?: true` and the URI passes the same scope check as `resources/subscribe`. Only those notifications follow, each carrying the subscription id in `_meta`. A request may name at most 1,000 `resourceSubscriptions` (more is `-32602`), and a URI named twice is honored once.

The stream is served by a session that lives as long as the stream does and does not expire when idle. `init/2` runs for it once, and the server emits into it the way it does in the handshake era, from its own callbacks: `Notifier.resource_updated/3`, `Notifier.tools_list_changed/1` and the other list-changed helpers, typically from `handle_info/2` after subscribing the session to the application's events in `init/2`. Other notifications, such as log messages, never reach the stream. When the session stops or the transport shuts down, the stream ends with a completion result for the `subscriptions/listen` request.

```elixir
@impl true
def init(_client_info, frame) do
  Phoenix.PubSub.subscribe(MyApp.PubSub, "reports:#{frame.assigns.current_user.id}")
  {:ok, frame}
end

@impl true
def handle_info({:report_ready, id}, frame) do
  Notifier.resource_updated(frame, "reports://#{id}")
  {:noreply, frame}
end
```

### Conditional startup

When running inside a Phoenix release, the HTTP-transport server follows the endpoint's lead: it starts only when Phoenix is serving requests, so nodes started for a migration or a remote console do not spin up MCP sessions. Outside Phoenix it starts unconditionally. To override the detection, pass `start:` explicitly:

```elixir
{MyApp.Server, transport: {:streamable_http, start: true}}
```

The `ANUBIS_MCP_SERVER` environment variable forces startup as well, mirroring how `PHX_SERVER` works for Phoenix.

### Connecting over HTTP

```elixir
{Anubis.Client,
 name: MyApp.MCPClient,
 transport: {:streamable_http, base_url: "https://api.example.com"},
 client_info: %{"name" => "MyApp", "version" => "1.0.0"},
 capabilities: %{}}
```

The endpoint path defaults to `/mcp`; set `mcp_path:` to change it. Pass `headers:` for anything the server requires, such as a bearer token:

```elixir
transport: {:streamable_http,
  base_url: "https://api.example.com",
  mcp_path: "/ai/mcp",
  headers: %{"authorization" => "Bearer #{token}"}}
```

The client transport takes part in era detection: it casts `:connect` to the client on start, and the client probes `server/discover` before trying the handshake (see [Building a Client](building-a-client.md#connection-eras)).

In the stateless era the transport derives the era headers from each outbound request body: the headers must agree with the body by specification, so the body is the source of truth. A request whose `_meta` declares 2026-07-28 is sent with `MCP-Protocol-Version` set to that version, plus `Mcp-Method` (always) and `Mcp-Name` for `tools/call`, `prompts/get` and `resources/read`, encoded so any header-safe value passes through unchanged and everything else travels as base64. A legacy request gets none of these headers and keeps the learned `MCP-Protocol-Version` behavior.

No session exists in this era: no `mcp-session-id` is ever sent or learned, and there is nothing to expire. `enable_sse: true` opens its GET stream only in the legacy era - a stateless server has no session to attach the stream to, so the option does nothing against one. Server-initiated traffic of this era flows through `subscriptions/listen`, which the client does not consume yet.

## Removed transports

The WebSocket client transport was removed in Anubis 2.1. It was never part of the MCP spec; use Streamable HTTP instead.

The HTTP+SSE transport from protocol version 2024-11-05 was removed in Anubis 2.0, together with support for that spec version. Use Streamable HTTP instead.

## Next steps

- [Authorization](authorization.md) secures HTTP transports with OAuth 2.1 bearer tokens.
- [Building a Server](building-a-server.md) and [Building a Client](building-a-client.md) cover what runs on top of the transport.
