defmodule Anubis.AuthorizationServer.Client do
  @moduledoc """
  A client an authorization server has resolved, from a pre-registered client
  store or a Client ID Metadata Document.

  `Anubis.AuthorizationServer.Clients.resolve/3` returns this struct. Fields the
  authorization and consent steps need:

    * `source` - `:pre_registered` or `:client_id_metadata_document`.
    * `redirect_uris` - check requests with `validate_redirect_uri/2`.
    * `grant_types` and `response_types` - for a Client ID Metadata Document,
      already filtered to what the authorization server supports.
    * `token_endpoint_auth_method` - the method selected for this client. For
      `"none"`, reject token requests that present client credentials with
      `invalid_client`. A pre-registered client that stores no method gets
      `"client_secret_basic"`, the RFC 7591 default; a Client ID Metadata
      Document without one gets `"none"`.
    * `trust` - `:trusted` or `:unverified`, from the host's trust policy. Pre-registered
      clients are `:trusted`.
    * `localhost_only?` - every redirect URI is on a loopback host. The consent
      screen should warn about such clients: any local program can receive the code.
    * `metadata` - the full document or stored registration, with string keys.

  MCP requires the consent screen to show the redirect URI's hostname; the
  Client ID Metadata Document draft also asks for the `client_id` hostname. Use
  `redirect_uri_host/1` and `client_id_host/1`, not `client_name` alone, which the
  client chooses freely.
  """

  alias Anubis.MCP.Error

  @type source :: :pre_registered | :client_id_metadata_document
  @type trust :: :trusted | :unverified

  @type t :: %__MODULE__{
          client_id: String.t(),
          source: source(),
          client_name: String.t() | nil,
          redirect_uris: [String.t()],
          grant_types: [String.t()],
          response_types: [String.t()],
          token_endpoint_auth_method: String.t(),
          scope: String.t() | nil,
          jwks: map() | nil,
          jwks_uri: String.t() | nil,
          trust: trust(),
          localhost_only?: boolean(),
          metadata: map()
        }

  @enforce_keys [:client_id, :source]
  defstruct [
    :client_id,
    :source,
    :client_name,
    :scope,
    :jwks,
    :jwks_uri,
    redirect_uris: [],
    grant_types: ["authorization_code"],
    response_types: ["code"],
    token_endpoint_auth_method: "none",
    trust: :unverified,
    localhost_only?: false,
    metadata: %{}
  ]

  @loopback_hosts ["localhost", "127.0.0.1", "::1"]

  @doc """
  Builds a client from string- or atom-keyed registration metadata.

  `client_id` and a non-empty list of `redirect_uris` strings are required.

  Without a `token_endpoint_auth_method`, in `metadata` or in `opts`, the method
  depends on `source`: `"client_secret_basic"` for `:pre_registered` (RFC 7591
  section 2), so a confidential client is never treated as a public one, and
  `"none"` for `:client_id_metadata_document`, as its draft requires.
  """
  @spec new(map(), source(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def new(metadata, source, opts \\ []) when is_map(metadata) do
    metadata = Map.new(metadata, fn {key, value} -> {to_string(key), value} end)
    redirect_uris = metadata["redirect_uris"]

    if is_binary(metadata["client_id"]) and metadata["client_id"] != "" and string_list?(redirect_uris) do
      {:ok,
       %__MODULE__{
         client_id: metadata["client_id"],
         source: source,
         client_name: metadata["client_name"],
         redirect_uris: redirect_uris,
         grant_types: Keyword.get(opts, :grant_types, metadata["grant_types"] || ["authorization_code"]),
         response_types: Keyword.get(opts, :response_types, metadata["response_types"] || ["code"]),
         token_endpoint_auth_method:
           Keyword.get(
             opts,
             :token_endpoint_auth_method,
             metadata["token_endpoint_auth_method"] || default_auth_method(source)
           ),
         scope: metadata["scope"],
         jwks: metadata["jwks"],
         jwks_uri: metadata["jwks_uri"],
         trust: Keyword.get(opts, :trust, if(source == :pre_registered, do: :trusted, else: :unverified)),
         localhost_only?: Enum.all?(redirect_uris, &loopback_uri?/1),
         metadata: metadata
       }}
    else
      {:error,
       Error.transport(:invalid_client_metadata, %{
         field: "redirect_uris",
         oauth_error: "invalid_client",
         transient: false
       })}
    end
  end

  defp default_auth_method(:pre_registered), do: "client_secret_basic"
  defp default_auth_method(:client_id_metadata_document), do: "none"

  @doc """
  Checks the `redirect_uri` of an authorization request against the client's
  registered redirect URIs.

  The match is exact, by simple string comparison, with one exception from
  RFC 8252 section 7.3: for an `http` redirect URI on a loopback host
  (`localhost`, `127.0.0.1` or `[::1]`), the port may differ, because native
  clients listen on an ephemeral port. Pass `loopback_any_port: false` to require
  exact matches only.

  A missing `redirect_uri` is rejected. On error, do not redirect the user agent:
  show the error to the user instead (reason `:invalid_redirect_uri`,
  `data.oauth_error` `"invalid_request"`).
  """
  @spec validate_redirect_uri(t(), String.t() | nil, keyword()) :: :ok | {:error, Error.t()}
  def validate_redirect_uri(%__MODULE__{redirect_uris: registered}, redirect_uri, opts \\ []) do
    cond do
      not is_binary(redirect_uri) ->
        invalid_redirect_uri()

      redirect_uri in registered ->
        :ok

      Keyword.get(opts, :loopback_any_port, true) and Enum.any?(registered, &loopback_match?(&1, redirect_uri)) ->
        :ok

      true ->
        invalid_redirect_uri()
    end
  end

  @doc """
  Returns the host of the client's `client_id` when it is a URL, otherwise `nil`.
  """
  @spec client_id_host(t()) :: String.t() | nil
  def client_id_host(%__MODULE__{client_id: client_id}), do: host(client_id)

  @doc """
  Returns the host of `redirect_uri`, to show on the consent screen.
  """
  @spec redirect_uri_host(String.t()) :: String.t() | nil
  def redirect_uri_host(redirect_uri), do: host(redirect_uri)

  defp host(url) do
    case URI.new(url) do
      {:ok, %URI{host: host}} when is_binary(host) and host != "" -> host
      _ -> nil
    end
  end

  defp loopback_match?(registered, requested) do
    with {:ok, %URI{scheme: "http", host: host} = registered} when host in @loopback_hosts <- URI.new(registered),
         {:ok, %URI{userinfo: nil, fragment: nil} = requested} <- URI.new(requested) do
      Map.take(registered, [:scheme, :host, :path, :query, :userinfo, :fragment]) ==
        Map.take(requested, [:scheme, :host, :path, :query, :userinfo, :fragment])
    else
      _ -> false
    end
  end

  defp loopback_uri?(uri) do
    match?({:ok, %URI{host: host}} when host in @loopback_hosts, URI.new(uri))
  end

  defp string_list?(value), do: is_list(value) and value != [] and Enum.all?(value, &(is_binary(&1) and &1 != ""))

  defp invalid_redirect_uri do
    {:error, Error.transport(:invalid_redirect_uri, %{oauth_error: "invalid_request", transient: false})}
  end
end
