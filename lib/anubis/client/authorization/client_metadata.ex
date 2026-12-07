defmodule Anubis.Client.Authorization.ClientMetadata do
  @moduledoc """
  Builds and validates OAuth client metadata for MCP clients.

  A Client ID Metadata Document is a JSON document the client serves at an HTTPS
  URL, and that URL is its `client_id`. Authorization servers that advertise
  `client_id_metadata_document_supported` fetch it in place of a registration step:

      {:ok, document} =
        ClientMetadata.document("https://app.example.com/oauth/client.json", %{
          client_name: "Example MCP Client",
          redirect_uris: ["https://app.example.com/oauth/callback"]
        })

  Serve `document` as JSON from exactly that URL. `validate_document/2` checks a
  document against the URL it is served from, for hosts that keep it as a static file.

  `registration_request/1` builds the body of an RFC 7591 Dynamic Client
  Registration request. Dynamic Client Registration is deprecated as of MCP
  `2026-07-28`; prefer a Client ID Metadata Document where the authorization
  server supports one.

  Redirect URIs must be `https`, `http` on a loopback host, or a private-use
  scheme in reverse domain name form such as `com.example.app:/callback`
  (RFC 8252), with no fragment. Other schemes, including `javascript:`, `data:`
  and `file:`, are rejected. `client_uri`, `logo_uri`, `policy_uri`, `tos_uri`
  and `jwks_uri` must be `https` URLs when present.

  Field names follow RFC 7591. Fields may be given with atom or string keys; the
  result always has string keys, ready to encode as JSON. Fields other than the
  ones validated here are passed through unchanged.

  Errors are `Anubis.MCP.Error` structs with reason `:invalid_client_metadata`
  and `data.field` naming the offending field.
  """

  alias Anubis.MCP.Error

  @type fields :: %{optional(atom() | String.t()) => term()}

  @shared_secret_methods ["client_secret_basic", "client_secret_post", "client_secret_jwt"]
  @shared_secret_fields ["client_secret", "client_secret_expires_at"]
  @application_types ["native", "web"]
  @loopback_hosts ["localhost", "127.0.0.1", "::1"]
  @url_fields ["client_uri", "logo_uri", "policy_uri", "tos_uri", "jwks_uri"]

  @rfc7591_defaults %{"grant_types" => ["authorization_code"], "response_types" => ["code"]}
  @defaults Map.put(@rfc7591_defaults, "token_endpoint_auth_method", "none")

  @doc """
  Builds a Client ID Metadata Document served at `client_id`.

  Requires `client_name` and `redirect_uris`. Defaults `grant_types` to
  `["authorization_code"]`, `response_types` to `["code"]` and
  `token_endpoint_auth_method` to `"none"`. A document has no shared secret, so
  `client_secret` and the `client_secret_*` authentication methods are rejected;
  use `"none"` or `"private_key_jwt"` with `jwks_uri` or `jwks`.
  """
  @spec document(String.t(), fields()) :: {:ok, map()} | {:error, Error.t()}
  def document(client_id, fields) when is_map(fields) do
    document =
      @defaults
      |> Map.merge(stringify(fields))
      |> Map.put("client_id", client_id)

    with :ok <- validate_document(document, client_id), do: {:ok, document}
  end

  @doc """
  Checks that `document` is a valid Client ID Metadata Document served at `url`.

  The URL must be a valid client identifier (see `validate_client_id/1`), and the
  document's `client_id` must equal it exactly, with no normalization.
  `grant_types` and `response_types` may be omitted, as RFC 7591 defaults them;
  `token_endpoint_auth_method` is required, because its RFC 7591 default
  (`client_secret_basic`) needs a shared secret.
  """
  @spec validate_document(map(), String.t()) :: :ok | {:error, Error.t()}
  def validate_document(document, url) when is_map(document) do
    # RFC 7591 defaults omitted grant_types and response_types. The default
    # token_endpoint_auth_method (client_secret_basic) is not allowed in a document,
    # so that one stays required.
    document = Map.merge(@rfc7591_defaults, document)

    with :ok <- validate_client_id(url),
         :ok <- check(document["client_id"] == url, "client_id"),
         :ok <- validate_common(document) do
      validate_no_shared_secret(document)
    end
  end

  def validate_document(_document, _url), do: invalid("document")

  @doc """
  Checks that `url` can be used as a Client ID Metadata Document URL.

  It must be an absolute `https` URL with a path other than `/`, no `.` or `..`
  path segments, no fragment and no user information. A query is allowed.
  """
  @spec validate_client_id(term()) :: :ok | {:error, Error.t()}
  def validate_client_id(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, path: path, userinfo: nil, fragment: nil}}
      when is_binary(host) and host != "" and is_binary(path) and path != "/" ->
        check(not (path |> String.split("/") |> Enum.any?(&dot_segment?/1)), "client_id")

      _ ->
        invalid("client_id")
    end
  end

  def validate_client_id(_url), do: invalid("client_id")

  @doc """
  Builds the body of a Dynamic Client Registration request (RFC 7591).

  Dynamic Client Registration is deprecated as of MCP `2026-07-28`.

  Requires `client_name` and `redirect_uris`. MCP clients must send an
  `application_type`, because OpenID Connect servers default it to `"web"`,
  which can reject native-style redirect URIs. When it is not given, it is
  `"native"` if every redirect URI uses loopback HTTP or a custom scheme, and
  `"web"` otherwise.
  """
  @spec registration_request(fields()) :: {:ok, map()} | {:error, Error.t()}
  def registration_request(fields) when is_map(fields) do
    request = Map.merge(@defaults, stringify(fields))

    with :ok <- check(not Map.has_key?(request, "client_id"), "client_id"),
         :ok <- validate_common(request) do
      request = Map.put_new_lazy(request, "application_type", fn -> application_type(request["redirect_uris"]) end)
      with :ok <- check(request["application_type"] in @application_types, "application_type"), do: {:ok, request}
    end
  end

  defp validate_common(document) do
    with :ok <- check(non_empty_string?(document["client_name"]), "client_name"),
         :ok <- validate_redirect_uris(document["redirect_uris"]),
         :ok <- check(string_list?(document["grant_types"]), "grant_types"),
         :ok <- check(string_list?(document["response_types"]), "response_types"),
         :ok <- validate_url_fields(document) do
      check(non_empty_string?(document["token_endpoint_auth_method"]), "token_endpoint_auth_method")
    end
  end

  defp validate_redirect_uris([_ | _] = uris) do
    check(Enum.all?(uris, &redirect_uri?/1), "redirect_uris")
  end

  defp validate_redirect_uris(_uris), do: invalid("redirect_uris")

  # An allowlist, not a blocklist: `https`, loopback `http` (RFC 8252 section 7.3), or a
  # private-use scheme in reverse domain name form (RFC 8252 section 7.1), such as
  # `com.example.app:/callback`. Rules out `javascript:`, `data:`, `file:` and the like.
  defp redirect_uri?(uri) when is_binary(uri) do
    case URI.new(uri) do
      {:ok, %URI{fragment: nil, userinfo: nil} = parsed} -> allowed_redirect?(parsed)
      _ -> false
    end
  end

  defp redirect_uri?(_uri), do: false

  defp allowed_redirect?(%URI{scheme: "https", host: host}), do: is_binary(host) and host != ""
  defp allowed_redirect?(%URI{scheme: "http", host: host}), do: host in @loopback_hosts
  defp allowed_redirect?(%URI{scheme: scheme}) when is_binary(scheme), do: String.contains?(scheme, ".")
  defp allowed_redirect?(_uri), do: false

  # Authorization servers may display or fetch these, so they must be plain https URLs.
  defp validate_url_fields(document) do
    case Enum.find(@url_fields, &(Map.has_key?(document, &1) and not https_url?(document[&1]))) do
      nil -> :ok
      field -> invalid(field)
    end
  end

  defp https_url?(value) when is_binary(value) do
    match?(
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, fragment: nil}} when is_binary(host) and host != "",
      URI.new(value)
    )
  end

  defp https_url?(_value), do: false

  # Also catches percent-encoded dot segments such as `%2e%2e`.
  defp dot_segment?(segment), do: String.downcase(segment) in [".", "..", "%2e", "%2e%2e", ".%2e", "%2e."]

  defp validate_no_shared_secret(document) do
    with :ok <- check(not Enum.any?(@shared_secret_fields, &Map.has_key?(document, &1)), "client_secret") do
      check(document["token_endpoint_auth_method"] not in @shared_secret_methods, "token_endpoint_auth_method")
    end
  end

  defp application_type(redirect_uris) do
    if Enum.all?(redirect_uris, &native_redirect?/1), do: "native", else: "web"
  end

  defp native_redirect?(uri) do
    case URI.new!(uri) do
      %URI{scheme: "http", host: host} -> host in @loopback_hosts
      %URI{scheme: "https"} -> false
      _custom_scheme -> true
    end
  end

  defp stringify(fields), do: Map.new(fields, fn {key, value} -> {to_string(key), value} end)

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""
  defp string_list?(value), do: is_list(value) and value != [] and Enum.all?(value, &non_empty_string?/1)

  defp check(true, _field), do: :ok
  defp check(false, field), do: invalid(field)

  defp invalid(field), do: {:error, Error.transport(:invalid_client_metadata, %{field: field})}
end
