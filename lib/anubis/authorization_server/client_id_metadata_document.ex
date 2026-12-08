defmodule Anubis.AuthorizationServer.ClientIdMetadataDocument do
  @moduledoc """
  Accepts Client ID Metadata Documents on an authorization server.

  With a Client ID Metadata Document, the `client_id` is an `https` URL, and the
  document served there describes the client. MCP `2026-07-28` prefers it to
  Dynamic Client Registration. This module follows
  `draft-ietf-oauth-client-id-metadata-document-03`, the latest draft (MCP cites
  `-00`). `resolve/2` turns such a `client_id` into an
  `Anubis.AuthorizationServer.Client`:

      {:ok, client} =
        ClientIdMetadataDocument.resolve("https://app.example.com/oauth/client.json",
          issuer: "https://auth.example.com",
          cache: {Anubis.AuthorizationServer.Cache.ETS, MyApp.ClientMetadataCache}
        )

  It:

    1. checks the `client_id` URL: `https`, with a path other than `/`, no
       fragment, user information or dot segments, and not equal to the server's
       own issuer or another server identifier;
    2. applies the host's trust policy;
    3. returns a fresh cached client, if any;
    4. fetches the document with `Anubis.AuthorizationServer.SafeFetch` (no
       special-use addresses, no redirects, 5 KiB and 5 s limits by default);
    5. validates it with `validate/3` and caches it according to its HTTP cache
       headers, capped by `:max_ttl`.

  When a re-fetch fails transiently, a stale cached client is still returned,
  for up to `:max_stale` seconds after it expired. Terminal failures remove the
  cached entry, and so does a successful response that must not be cached.

  A cached document is validated again on every call, under that call's options,
  so issuers with different supported methods or grant types can share a cache. A `:client_id_mismatch` failure means the document changed owner:
  revoke the client's outstanding refresh tokens.

  Most `Anubis.AuthorizationServer.Clients.resolve/3` callers do not call this
  module directly.

  ## Options

    * `:issuer` - the authorization server's issuer. A `client_id` equal to it is rejected.
    * `:server_identifiers` - other authorization server and resource server
      identifiers (for example your MCP resource URIs) that must not be used as a
      `client_id` either (draft section 10.1).
    * `:trust_policy` - `fn client_id -> :trusted | :unverified | {:reject, reason} end`,
      called before any fetch. Use it for a domain allow or deny list. The default
      returns `:unverified` for every client. `{:reject, reason}` fails with
      `:untrusted_client`.
    * `:cache` - `{module, cache}` implementing `Anubis.AuthorizationServer.Cache`.
      Without it, every call fetches.
    * `:default_ttl`, `:max_ttl` - see `Anubis.AuthorizationServer.Cache.ttl/2`.
    * `:max_stale` - seconds a stale entry may be served on transient failures
      (default `3_600`).
    * `:grant_types_supported`, `:response_types_supported`,
      `:token_endpoint_auth_methods_supported` - see `validate/3`.
    * `:fetch` - `fn url, opts -> {:ok, response} | {:error, error} end`, replacing
      `SafeFetch.get/2`, for example to go through an egress proxy. It must keep the
      same protections.
    * Other options, such as `:max_bytes`, `:timeout` and `:allow_loopback`, are
      passed to `SafeFetch.get/2`.

  ## Errors

  Errors are `Anubis.MCP.Error` structs with `data.oauth_error` (`"invalid_client"`
  for every failure here) and `data.transient`. On the authorization endpoint,
  never redirect to the client on failure: show the error to the user. On the
  token endpoint, answer `invalid_client`, or `503` when `data.transient` is
  true. `Anubis.AuthorizationServer.error_response/1` does this mapping.
  """

  alias Anubis.AuthorizationServer.Cache
  alias Anubis.AuthorizationServer.Client
  alias Anubis.AuthorizationServer.SafeFetch
  alias Anubis.Client.Authorization.ClientMetadata
  alias Anubis.MCP.Error

  @default_grant_types ["authorization_code", "refresh_token"]
  @default_response_types ["code"]
  @default_auth_methods ["none", "private_key_jwt"]
  @default_max_stale 3_600

  @doc """
  Returns whether `client_id` should be resolved as a Client ID Metadata Document URL.

  This is a quick check on the form (`https://`); `resolve/2` validates the URL fully.
  Client IDs an authorization server issues itself should therefore never start
  with `https://`.
  """
  @spec url?(term()) :: boolean()
  def url?(client_id), do: is_binary(client_id) and String.starts_with?(client_id, "https://")

  @doc """
  Resolves `client_id` into a client. See the module documentation.
  """
  @spec resolve(String.t(), keyword()) :: {:ok, Client.t()} | {:error, Error.t()}
  def resolve(client_id, opts \\ []) do
    with :ok <- validate_client_id(client_id, opts),
         {:ok, trust} <- trust(client_id, opts) do
      case cached(client_id, opts) do
        {:fresh, entry} -> serve(entry, client_id, trust, opts)
        stale -> fetch_and_cache(client_id, stale, trust, opts)
      end
    end
  end

  @doc """
  Validates a fetched `document` for the client identifier URL `url`, and builds a client.

  The document is a decoded JSON object, so every key must be a string; a map
  with any other key is rejected with `field: "document"`.

  Checks, following MCP `2026-07-28` and the Client ID Metadata Document draft:

    * the document's `client_id` equals `url` exactly (`:client_id_mismatch`);
    * the document passes `Anubis.Client.Authorization.ClientMetadata.validate_document/2`:
      `client_name` and `redirect_uris` are present (MCP requires them of clients);
      redirect URIs are `https`, or `http` on a loopback host; URL-valued fields
      are `https`; no `client_secret` or `client_secret_expires_at`, no
      shared-secret authentication method, only public keys in `jwks`, and `jwks`
      or `jwks_uri` when `private_key_jwt` is declared;
    * `grant_types` and `response_types` are filtered to `:grant_types_supported`
      (default `["authorization_code", "refresh_token"]`) and
      `:response_types_supported` (default `["code"]`); an empty result is
      `:unsupported_grant_types` or `:unsupported_response_types`;
    * the token endpoint authentication method is the first of the client's
      `token_endpoint_auth_methods_supported` (or its singular
      `token_endpoint_auth_method`, or `"none"` when both are absent) that is in
      `:token_endpoint_auth_methods_supported` (default `["none", "private_key_jwt"]`);
      otherwise `:unsupported_token_endpoint_auth_method`.

  The returned client has `trust: :unverified`.
  """
  @spec validate(term(), String.t(), keyword()) :: {:ok, Client.t()} | {:error, Error.t()}
  def validate(document, url, opts \\ [])

  def validate(%{} = document, url, opts) do
    # The steps below read fields by string name. validate_metadata/2 and Client.new/3
    # also accept atom keys, so a mixed map would be validated as one thing and read
    # as another.
    with :ok <- check(Enum.all?(Map.keys(document), &is_binary/1), :invalid_client_metadata, %{field: "document"}),
         :ok <- check(document["client_id"] == url, :client_id_mismatch),
         :ok <- validate_metadata(document, url),
         {:ok, auth_method} <- select_auth_method(document, opts),
         {:ok, grant_types} <-
           filter(document, "grant_types", Keyword.get(opts, :grant_types_supported, @default_grant_types)),
         {:ok, response_types} <-
           filter(document, "response_types", Keyword.get(opts, :response_types_supported, @default_response_types)) do
      Client.new(document, :client_id_metadata_document,
        grant_types: grant_types,
        response_types: response_types,
        token_endpoint_auth_method: auth_method,
        trust: :unverified
      )
    end
  end

  def validate(_document, _url, _opts), do: error(:invalid_client_metadata, %{field: "document"})

  defp validate_client_id(client_id, opts) do
    cond do
      match?({:error, _}, ClientMetadata.validate_client_id(client_id)) -> error(:invalid_client_id)
      client_id in [Keyword.get(opts, :issuer) | Keyword.get(opts, :server_identifiers, [])] -> error(:invalid_client_id)
      true -> :ok
    end
  end

  defp trust(client_id, opts) do
    case Keyword.get(opts, :trust_policy, fn _ -> :unverified end).(client_id) do
      trust when trust in [:trusted, :unverified] -> {:ok, trust}
      {:reject, reason} -> error(:untrusted_client, %{original_reason: reason})
    end
  end

  defp cached(client_id, opts) do
    with {module, cache} <- Keyword.get(opts, :cache),
         {:ok, entry} <- module.get(cache, client_id) do
      if entry.expires_at > now(), do: {:fresh, entry}, else: {:stale, entry}
    else
      _ -> :miss
    end
  end

  # The cached client was built under the options of the call that fetched it: its
  # authentication method, grant types and response types depend on them. Build it
  # again from the document under the options of this call.
  defp serve(entry, client_id, trust, opts) do
    with {:ok, client} <- validate(entry.client.metadata, client_id, opts), do: {:ok, %{client | trust: trust}}
  end

  defp fetch_and_cache(client_id, stale, trust, opts) do
    case fetch(client_id, opts) do
      {:ok, client, ttl} ->
        store(client_id, client, ttl, opts)
        {:ok, %{client | trust: trust}}

      {:error, %Error{data: %{transient: true}}} = error ->
        serve_stale(stale, client_id, trust, opts, error)

      {:error, %Error{data: %{transient: false}}} = error ->
        delete(client_id, opts)
        error

      error ->
        error
    end
  end

  # The entry was within its discard time when it was read, but the fetch took time since.
  # This call's `:max_stale` applies too: the entry may have been stored under a longer one.
  defp serve_stale({:stale, entry}, client_id, trust, opts, error) do
    max_stale = Keyword.get(opts, :max_stale, @default_max_stale)

    with true <- min(entry.discard_at, entry.expires_at + max_stale) > now(),
         {:ok, client} <- serve(entry, client_id, trust, opts) do
      {:ok, client}
    else
      _ -> error
    end
  end

  defp serve_stale(_miss, _client_id, _trust, _opts, error), do: error

  defp fetch(client_id, opts) do
    fetcher = Keyword.get(opts, :fetch, &SafeFetch.get/2)

    with {:ok, response} <- fetcher.(client_id, opts),
         {:ok, document} <- decode(response),
         {:ok, client} <- validate(document, client_id, opts) do
      {:ok, client, Cache.ttl(response.headers, opts)}
    else
      {:error, %Error{data: %{oauth_error: _}}} = error -> error
      {:error, %Error{} = error} -> {:error, %{error | data: Map.put(error.data, :oauth_error, "invalid_client")}}
    end
  end

  defp decode(%{status: 200, headers: headers, body: body}) do
    with true <- json_content_type?(headers),
         {:ok, %{} = document} <- JSON.decode(body) do
      {:ok, document}
    else
      _ -> error(:invalid_client_metadata, %{field: "document"})
    end
  end

  defp decode(%{status: status}) do
    error(:client_metadata_http_error, %{status: status, transient: status >= 500 or status in [408, 429]})
  end

  defp json_content_type?(headers) do
    case List.keyfind(headers, "content-type", 0) do
      {_, value} ->
        media_type = value |> String.split(";") |> hd() |> String.trim() |> String.downcase()

        media_type == "application/json" or
          (String.starts_with?(media_type, "application/") and String.ends_with?(media_type, "+json"))

      nil ->
        false
    end
  end

  # Not cacheable. Drop an earlier entry too: the document may have changed, and the
  # old one would otherwise be served as stale when a later fetch fails.
  defp store(client_id, _client, 0, opts), do: delete(client_id, opts)

  defp store(client_id, client, ttl, opts) do
    with {module, cache} <- Keyword.get(opts, :cache) do
      expires_at = now() + ttl
      discard_at = expires_at + Keyword.get(opts, :max_stale, @default_max_stale)
      module.put(cache, client_id, %{client: client, expires_at: expires_at, discard_at: discard_at})
    end

    :ok
  end

  defp delete(client_id, opts) do
    with {module, cache} <- Keyword.get(opts, :cache), do: module.delete(cache, client_id)
    :ok
  end

  # Draft -03 section 5: prefer the plural token_endpoint_auth_methods_supported, fall
  # back to the singular, and assume "none" without either; never apply the RFC 7591
  # default (client_secret_basic). validate_metadata/2 has already checked the values.
  defp select_auth_method(document, opts) do
    methods =
      case document do
        %{"token_endpoint_auth_methods_supported" => methods} -> methods
        %{"token_endpoint_auth_method" => method} -> [method]
        _ -> ["none"]
      end

    supported = Keyword.get(opts, :token_endpoint_auth_methods_supported, @default_auth_methods)

    case Enum.find(methods, &(&1 in supported)) do
      nil -> error(:unsupported_token_endpoint_auth_method, %{token_endpoint_auth_methods_supported: methods})
      method -> {:ok, method}
    end
  end

  defp validate_metadata(document, url) do
    case ClientMetadata.validate_document(document, url) do
      :ok -> :ok
      {:error, %Error{data: data}} -> error(:invalid_client_metadata, data)
    end
  end

  # RFC 7591 defaults, already accepted by validate_metadata/2.
  @rfc7591_defaults %{"grant_types" => ["authorization_code"], "response_types" => ["code"]}
  @unsupported %{"grant_types" => :unsupported_grant_types, "response_types" => :unsupported_response_types}

  # The draft requires filtering both lists to what the server supports, and
  # rejecting the client with invalid_client when nothing is left.
  defp filter(document, field, supported) do
    case Enum.filter(Map.get(document, field, @rfc7591_defaults[field]), &(&1 in supported)) do
      [] -> error(@unsupported[field], %{field: field})
      values -> {:ok, values}
    end
  end

  defp now, do: System.system_time(:second)

  defp check(condition, reason, data \\ %{})
  defp check(true, _reason, _data), do: :ok
  defp check(false, reason, data), do: error(reason, data)

  defp error(reason, data \\ %{}) do
    data = Map.merge(%{oauth_error: "invalid_client", transient: false}, data)
    {:error, Error.transport(reason, data)}
  end
end
