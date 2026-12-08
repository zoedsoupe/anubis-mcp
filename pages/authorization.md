# Authorization

Anubis supports OAuth 2.1 bearer token authorization for HTTP-based transports (`:streamable_http`). STDIO transport is exempt per the MCP specification.

## Quick Start

```elixir
defmodule MyApp.MCPServer do
  use Anubis.Server,
    transport: :streamable_http,
    authorization: [
      authorization_servers: ["https://auth.example.com"],
      resource: "https://api.example.com",
      scopes_supported: ["tools:read", "tools:write"],
      validator: {Anubis.Server.Authorization.JWTValidator,
        jwks_uri: "https://auth.example.com/.well-known/jwks.json"}
    ]
end
```

Every request to the server must include a valid bearer token:

```http
Authorization: Bearer <token>
```

Requests without a token or with an invalid token receive a `401 Unauthorized` response with a `WWW-Authenticate` header pointing to the protected resource metadata document.

## Validators

### JWT Validator

Validates signed JWTs by fetching the authorization server's JWKS. Requires the optional `:jose` dependency:

```elixir
{:jose, "~> 1.11"}
```

```elixir
validator: {Anubis.Server.Authorization.JWTValidator,
  jwks_uri: "https://auth.example.com/.well-known/jwks.json",
  issuer: "https://auth.example.com"   # optional iss validation
}
```

JWKS responses are cached in `:persistent_term` for 5 minutes per `jwks_uri`.

### Introspection Validator

Validates tokens via RFC 7662 introspection. Works with any token format:

```elixir
validator: {Anubis.Server.Authorization.IntrospectionValidator,
  introspection_endpoint: "https://auth.example.com/introspect",
  client_id: "my-resource-server",       # optional Basic auth
  client_secret: "my-secret"
}
```

### Custom Validator

Implement `Anubis.Server.Authorization.Validator` for any other token format:

```elixir
defmodule MyApp.TokenValidator do
  @behaviour Anubis.Server.Authorization.Validator

  @impl true
  def validate_token(token, _config) do
    case MyApp.Token.verify(token) do
      {:ok, claims} -> {:ok, claims}
      {:error, reason} -> {:error, reason}
    end
  end
end
```

## Scope Enforcement

Declare required scopes on individual components:

```elixir
defmodule MyApp.WriteFileTool do
  use Anubis.Server.Component, type: :tool, scopes: ["files:write"]

  schema do
    field :path, :string, required: true
    field :content, :string, required: true
  end

  def execute(params, frame) do
    # Only reached when caller has "files:write" scope
    {:reply, Response.text(Response.tool(), "Written"), frame}
  end
end
```

Callers missing required scopes receive an MCP execution error indicating `insufficient_scope` with the required and granted scopes in the error payload.

## Accessing Claims in Handlers

Validated claims are available on the frame:

```elixir
def execute(params, frame) do
  subject = Anubis.Server.Frame.subject(frame)      # "user-123"
  scopes  = Anubis.Server.Frame.scopes(frame)       # ["tools:read", "tools:write"]
  auth    = Anubis.Server.Frame.authorization(frame) # full claims map

  if Anubis.Server.Frame.has_scope?(frame, "admin") do
    # privileged path
  end

  {:reply, Response.text(Response.tool(), "Hello #{subject}"), frame}
end
```

## Protected Resource Metadata

The server serves the RFC 9728 metadata document at:

```http
GET /.well-known/oauth-protected-resource
```

Response:

```json
{
  "resource": "https://api.example.com",
  "authorization_servers": ["https://auth.example.com"],
  "scopes_supported": ["tools:read", "tools:write"],
  "bearer_methods_supported": ["header"]
}
```

The Streamable HTTP plug handles this path inline when it is mounted at the root of the host. If you mount the MCP plug under a sub-path (e.g. `/mcp`), requests to `/.well-known/oauth-protected-resource` never reach the plug. In that case mount `Anubis.Server.Transport.WellKnown` as a sibling route:

```elixir
# Plug.Router
forward "/.well-known/oauth-protected-resource",
  to: Anubis.Server.Transport.WellKnown,
  init_opts: [server: MyApp.MCPServer]

forward "/mcp", to: Anubis.Server.Transport.StreamableHTTP.Plug,
  init_opts: [server: MyApp.MCPServer]
```

```elixir
# Phoenix
forward "/.well-known/oauth-protected-resource",
  Anubis.Server.Transport.WellKnown,
  server: MyApp.MCPServer
```

## Standards

| Standard        | Coverage                                                              |
| --------------- | --------------------------------------------------------------------- |
| RFC 6750        | Bearer token usage on `Authorization` header                          |
| RFC 9728        | Protected Resource Metadata (`/.well-known/oauth-protected-resource`) |
| RFC 8707        | Audience validation (`aud` claim against `resource` URI)              |
| RFC 7662        | Token Introspection                                                   |
| RFC 7519 + 7517 | JWT + JWKS verification                                               |

## Client-side discovery

`Anubis.Client.Authorization.discover/2` discovers the metadata needed by an OAuth client, using the application's existing Finch pool. The URL is the full MCP endpoint, including its path:

```elixir
alias Anubis.Client.Authorization

{:ok, metadata} = Authorization.discover("https://mcp.example.com/api/mcp")

metadata.authorization_endpoint
metadata.token_endpoint
metadata.resource
```

Discovery first requests `/.well-known/oauth-protected-resource/api/mcp`, then the root metadata location if the first returns 404 or 405. It discovers the selected issuer through OAuth authorization server metadata, then the two OIDC locations defined by MCP for issuers with paths. Invalid documents fail validation instead of falling through to another location. Missing metadata is an error, not evidence that the server permits unauthenticated access.

The result is an `Anubis.Client.Authorization.Metadata` struct. Pass its `resource` value in **both authorization and token requests** as required by RFC 8707. Keep using `mcp_url` as the MCP connection URL: a root metadata document may identify a broader resource. `scopes_supported` describes resource scopes; a challenge's `scope` is separate and authoritative for the challenged request.

### Reactive discovery

The HTTP transport preserves `WWW-Authenticate` on a 401, and on a 403 carrying `error="insufficient_scope"`. Direct transport calls return `{:error, {:authorization_required, challenge}}`. Client calls wrap that value in `Anubis.MCP.Error.data.original_reason`; this also works through `await_ready/2` when initialization requires authorization:

```elixir
alias Anubis.Client
alias Anubis.Client.Authorization
alias Anubis.MCP.Error

case Client.await_ready(MyApp.MCPClient) do
  :ok ->
    :ok

  {:error, %Error{data: %{original_reason: {:authorization_required, challenge}}}} ->
    Authorization.discover(challenge.mcp_url, challenge: challenge)
end
```

The challenge retains the original header values, HTTP status, `scope`, `error` and `error_description`. Its `resource_metadata` URL takes precedence over well-known locations. Distinct Bearer challenges are rejected as ambiguous. An authorization failure during initialization leaves the client alive and releases initialization waiters with the error; it does not retry or open a browser. After obtaining a token, the host can restart the client with its normal `Authorization: Bearer ...` transport header.

### Issuer selection and network access

If resource metadata advertises multiple authorization servers, discovery returns an error with reason `:authorization_server_selection_required` and the list in `error.data.authorization_servers`. Select an advertised issuer explicitly:

```elixir
Authorization.discover("https://mcp.example.com/api/mcp",
  authorization_server: "https://auth.example.com/tenant"
)
```

The returned resource and issuer identifiers are checked against the discovery context; endpoint URLs and metadata fields are validated. HTTPS is required. Local development can opt into HTTP on `localhost`, `127.0.0.1` or `::1` with `allow_insecure_localhost: true`.

Metadata requests carry no bearer tokens or other credentials, do not follow redirects, and accept responses up to 1 MiB. Each fetch defaults to `receive_timeout: 5_000` and `request_timeout: 10_000`. For HTTP/1, these bound idle time between chunks and total response time, respectively; the total timeout is best effort, so it may overrun while waiting for a chunk. Finch HTTP/2 pools instead apply `receive_timeout` to the whole response and cancel the stream on expiry; they ignore `request_timeout`. These limits apply per fetch, not to the entire discovery sequence with its fallback locations.

Configure `:finch_name` and `:http_options` to use an application-owned pool and override the timeouts. Raising them or using `:infinity` relaxes or disables the corresponding protection. `:url_policy` accepts a `fn url -> :ok | {:error, reason} end` callback before every metadata fetch. Hosts accepting untrusted MCP URLs must apply their own egress policy, including private-address and DNS-rebinding restrictions; HTTPS and identifier validation alone do not provide SSRF protection.

MCP clients must use PKCE with `S256`. Discovery refuses an authorization server whose metadata omits `code_challenge_methods_supported` or does not list `S256`, with reason `:pkce_not_supported`.

### Client registration

MCP `2026-07-28` deprecates Dynamic Client Registration (DCR) in favour of Client ID Metadata Documents (CIMD). DCR remains available for backwards compatibility. `Anubis.Client.Authorization.Registration.select/2` applies the spec's priority order to the discovered metadata:

1. pre-registered credentials for that authorization server's `issuer`;
2. a Client ID Metadata Document, if the server sets `client_id_metadata_document_supported`;
3. Dynamic Client Registration, if the server has a `registration_endpoint`.

```elixir
alias Anubis.Client.Authorization.{ClientMetadata, Registration}

case Registration.select(metadata,
       pre_registered_clients: %{"https://auth.example.com" => %{client_id: "abc"}},
       client_id_metadata_document: "https://app.example.com/oauth/client.json"
     ) do
  {:ok, {:pre_registered, credentials}} -> credentials
  {:ok, {:client_id_metadata_document, client_id}} -> %{client_id: client_id}
  {:ok, {:dynamic_client_registration, endpoint}} -> register_and_store(endpoint, metadata.authorization_server)
  {:error, %{reason: :client_registration_unavailable}} -> ask_user_for_client_details()
end
```

Pre-registered and DCR credentials belong to the issuer that issued them. They are looked up by exact `issuer` and never reused for another authorization server, so store DCR results under `metadata.authorization_server` and pass them back as `:pre_registered_clients`. Pass `dynamic_client_registration: false` to never select DCR. `Registration.deprecated?/1` reports whether a selection uses a deprecated approach.

Anubis follows `draft-ietf-oauth-client-id-metadata-document-03`, the latest CIMD draft; MCP `2026-07-28` cites `-00`.

`ClientMetadata.document/2` builds the document to serve at the CIMD URL. The URL must be `https` with a path other than `/`, and the document's `client_id` must equal it exactly. A query is accepted, but the draft says a client ID SHOULD NOT have one. `client_name` and `redirect_uris` are required, and shared-secret authentication is rejected. The document declares its authentication methods in `token_endpoint_auth_methods_supported` (default `["none"]`), as the draft recommends; a document without it, or without the NOT RECOMMENDED singular `token_endpoint_auth_method`, means `none`. Declaring `private_key_jwt` requires `jwks` or `jwks_uri`. Redirect URIs must be `https` or loopback `http`, as MCP requires; private-use schemes such as `com.example.app:/callback`, `javascript:`, `data:`, `file:` and other schemes are rejected. `logo_uri`, `client_uri`, `jwks_uri`, `policy_uri` and `tos_uri` must be `https`. `jwks` and `jwks_uri` are mutually exclusive, and an inline `jwks` may hold only public keys, since the document is public:

```elixir
{:ok, document} =
  ClientMetadata.document("https://app.example.com/oauth/client.json", %{
    client_name: "Example MCP Client",
    redirect_uris: ["https://app.example.com/oauth/callback"]
  })
```

For DCR, `ClientMetadata.registration_request/1` builds the RFC 7591 request body. It always includes `application_type`, which MCP requires: `"native"` when every redirect URI is loopback HTTP, `"web"` otherwise, unless you set it explicitly.

To defend against mix-up attacks (RFC 9207), record `metadata.authorization_server` before redirecting, and compare it with the `iss` parameter of the authorization response before redeeming the code. If `metadata.authorization_response_iss_parameter_supported` is true, reject a response that has no `iss`.

Consent UI, sending the registration request, PKCE, token storage and refresh remain the responsibility of the host application's OAuth client.

## Authorization server helpers

Anubis does not run an authorization server, but `Anubis.AuthorizationServer` offers opt-in helpers for a host application's own authorization server to accept Client ID Metadata Documents and pre-registered clients as MCP `2026-07-28` requires. Nothing starts unless you call it or add it to your supervision tree. Consent, authorization codes, PKCE verification, tokens and the HTTP endpoints stay with the host.

### Advertising support

`Anubis.AuthorizationServer.Metadata.build/1` builds RFC 8414 metadata. It sets `client_id_metadata_document_supported: true` and `code_challenge_methods_supported: ["S256"]`, and refuses a list without `S256`, since MCP clients refuse such servers. It also sets `authorization_response_iss_parameter_supported: true`, so your authorization responses, including error responses, must carry `iss` (RFC 9207). CIMD draft `-03` makes `iss` mandatory for servers that accept CIMD, so the builder refuses `false` while `client_id_metadata_document_supported` is `true`. `registration_endpoint` is omitted unless given, as Dynamic Client Registration is deprecated. Further fields go in `:extra`; a field that has an option, such as `registration_endpoint`, must be passed as that option so it is validated. `Anubis.AuthorizationServer.WellKnown` serves the document:

```elixir
# Phoenix router
get "/.well-known/oauth-authorization-server", Anubis.AuthorizationServer.WellKnown,
  issuer: "https://auth.example.com",
  authorization_endpoint: "https://auth.example.com/authorize",
  token_endpoint: "https://auth.example.com/token",
  scopes_supported: ["mcp"]
```

### Resolving clients

`Anubis.AuthorizationServer.Clients.resolve/3` resolves the `client_id` of an authorization or token request. It asks your `Anubis.AuthorizationServer.ClientStore` first, keyed by issuer and client ID, so pre-registered (and DCR) clients of one issuer are never used for another. A stored client without `token_endpoint_auth_method` authenticates with `client_secret_basic`, the RFC 7591 default, so store `"none"` for public clients. Otherwise an `https` client ID is fetched and validated as a Client ID Metadata Document:

```elixir
alias Anubis.AuthorizationServer
alias Anubis.AuthorizationServer.{Client, Clients}

# In your supervision tree
{Anubis.AuthorizationServer.Cache.ETS, name: MyApp.ClientMetadataCache}

# In the authorization endpoint
with {:ok, client} <-
       Clients.resolve("https://auth.example.com", params["client_id"],
         client_store: {MyApp.ClientStore, []},
         client_id_metadata_document: [
           cache: {AuthorizationServer.Cache.ETS, MyApp.ClientMetadataCache},
           trust_policy: &MyApp.ClientTrust.check/1
         ]
       ),
     :ok <- Client.validate_redirect_uri(client, params["redirect_uri"]) do
  render_consent(conn, client)
else
  # Never redirect to the client here: show the error to the user.
  {:error, error} -> render_error(conn, error)
end
```

A document is accepted when:

- the client ID is an `https` URL with a path other than `/`, without fragment, user information or dot segments, and is neither the server's own issuer nor one of the other server identifiers passed as `:server_identifiers`, such as your MCP resource URIs;
- the trust policy does not reject it. `trust_policy` returns `:trusted`, `:unverified` or `{:reject, reason}` before anything is fetched; the result is kept in `client.trust`;
- it is fetched with `Anubis.AuthorizationServer.SafeFetch`: `https` only, never from a special-use (private, loopback, link-local and so on) address after DNS resolution, connecting to the vetted address so DNS rebinding cannot change it, without following redirects, and within 5 KiB and 5 seconds by default;
- the response is `200` with a JSON content type, and its `client_id` equals the URL exactly, without normalization;
- it has `client_name` and `redirect_uris`; redirect URIs are `https` or loopback `http`; it has no `client_secret` or shared-secret authentication method, and no private keys;
- `grant_types` and `response_types` still contain something once filtered to what the server supports, and one of the client's `token_endpoint_auth_methods_supported` is supported. The singular `token_endpoint_auth_method` is read only when the list is absent, and must be in the list when both are present; with neither, the method is `none`, never the RFC 7591 default `client_secret_basic`.

Every failure is an `Anubis.MCP.Error` with `data.oauth_error` (`"invalid_client"`, or `"invalid_request"` for a redirect URI mismatch) and `data.transient`. `AuthorizationServer.error_response/1` maps it to a token endpoint response, with `503` for transient failures. A `:client_id_mismatch` means the document no longer describes this client: revoke its refresh tokens.

Valid documents are cached according to `Cache-Control` (`max-age`, `s-maxage`, `no-store`, `no-cache` and `Age`), with a 5-minute default and a 24-hour maximum. Errors and invalid documents are never cached. When a re-fetch fails transiently, the stale client is served for up to an hour (`:max_stale`); a terminal failure removes it, and so does a refreshed document that must not be cached. A cached document is validated again on every call, under that call's options, so issuers that support different methods or grant types can share a cache. `Anubis.AuthorizationServer.Cache.ETS` is bounded and single-node; implement `Anubis.AuthorizationServer.Cache` to share a cache between nodes.

`Client.validate_redirect_uri/3` requires an exact string match, except that a loopback `http` redirect URI may use any port (RFC 8252). The consent screen must show the redirect URI's hostname (`Client.redirect_uri_host/1`), and should show the client ID's (`Client.client_id_host/1`), not just the self-declared `client_name`. Warn the user when `client.localhost_only?` is true: any program on their machine could receive the authorization code. Scope consent to at least the pair of client ID and `resource`.

To fetch other URLs from a document, such as `jwks_uri` or `logo_uri`, use `SafeFetch.get/2` too: the same SSRF rules apply.
