defmodule Anubis.Client.Authorization.ClientMetadata do
  @moduledoc """
  Builds and validates OAuth client metadata for MCP clients.

  A Client ID Metadata Document is a JSON document the client serves at an HTTPS
  URL, and that URL is its `client_id`. Authorization servers that advertise
  `client_id_metadata_document_supported` fetch it in place of a registration step.
  This module follows `draft-ietf-oauth-client-id-metadata-document-03`, the
  latest draft; MCP `2026-07-28` cites `-00`.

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

  Redirect URIs must be `https`, or `http` on a loopback host, with no fragment:
  MCP `2026-07-28` requires every redirect URI to be either `localhost` or
  `https`. Other schemes, including private-use schemes such as
  `com.example.app:/callback`, `javascript:`, `data:` and `file:`, are rejected.
  `client_uri`, `logo_uri`, `policy_uri`, `tos_uri` and `jwks_uri` must be
  `https` URLs when present.

  `jwks` and `jwks_uri` are mutually exclusive. An inline `jwks` must be a JWK Set
  of public keys only: symmetric (`oct`) keys and keys carrying private members
  such as `d` are rejected, so a document never publishes signing secrets. `RSA`,
  `EC` and `OKP` keys must also carry their required public parameters.

  A document declares its token endpoint authentication methods in
  `token_endpoint_auth_methods_supported`, as the draft recommends. The singular
  `token_endpoint_auth_method` is NOT RECOMMENDED by the draft; when present it
  must be one of the listed methods.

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
  # Private or secret JWK members (RFC 7518 sections 6.2.2, 6.3.2 and 6.4.1; RFC 8037;
  # RFC 9964 section 3 for `priv`, the seed of an AKP key such as ML-DSA).
  @private_jwk_members ["d", "p", "q", "dp", "dq", "qi", "oth", "k", "priv"]
  # Required public members by key type (RFC 7518 sections 6.2.1 and 6.3.1; RFC 8037
  # section 2). All are base64url values except `crv`, which names a curve.
  @public_jwk_members %{"EC" => ["crv", "x", "y"], "OKP" => ["crv", "x"], "RSA" => ["n", "e"]}

  @rfc7591_defaults %{"grant_types" => ["authorization_code"], "response_types" => ["code"]}
  @document_defaults Map.put(@rfc7591_defaults, "token_endpoint_auth_methods_supported", ["none"])
  @registration_defaults Map.put(@rfc7591_defaults, "token_endpoint_auth_method", "none")

  @doc """
  Builds a Client ID Metadata Document served at `client_id`.

  Requires `client_name` and `redirect_uris`, which MCP requires of clients.
  Defaults `grant_types` to `["authorization_code"]`, `response_types` to
  `["code"]` and `token_endpoint_auth_methods_supported` to `["none"]`. Given
  only the singular `token_endpoint_auth_method`, the list is derived from it.

  A document has no shared secret, so `client_secret` and the `client_secret_*`
  authentication methods are rejected; use `"none"`, or `"private_key_jwt"` with
  `jwks_uri` or `jwks`.
  """
  @spec document(String.t(), fields()) :: {:ok, map()} | {:error, Error.t()}
  def document(client_id, fields) when is_map(fields) do
    fields = stringify(fields)

    fields =
      case fields do
        %{"token_endpoint_auth_methods_supported" => _} -> fields
        %{"token_endpoint_auth_method" => method} -> Map.put(fields, "token_endpoint_auth_methods_supported", [method])
        _ -> fields
      end

    document =
      @document_defaults
      |> Map.merge(fields)
      |> Map.put("client_id", client_id)

    with :ok <- validate_document(document, client_id), do: {:ok, document}
  end

  @doc """
  Checks that `document` is a valid Client ID Metadata Document served at `url`.

  The URL must be a valid client identifier (see `validate_client_id/1`), and the
  document's `client_id` must equal it exactly, with no normalization.
  `grant_types` and `response_types` may be omitted, as RFC 7591 defaults them.
  Without `token_endpoint_auth_methods_supported` or `token_endpoint_auth_method`,
  the method is `"none"`, as the draft requires; the RFC 7591 default
  (`client_secret_basic`) does not apply. A document that declares
  `private_key_jwt` must carry `jwks` or `jwks_uri`.

  Field names may be atoms or strings. A document that has the same field under
  both, such as `:jwks` and `"jwks"`, is rejected with `field: "document"`,
  because only one of the two values would be checked. The same holds inside
  `jwks`, with `field: "jwks"`.
  """
  @spec validate_document(map(), String.t()) :: :ok | {:error, Error.t()}
  def validate_document(document, url) when is_map(document) do
    # Checks look fields up by string name, so an atom-keyed `:client_secret` or
    # `:jwks` must not slip past them.
    with {:ok, fields} <- unambiguous(document, "document"),
         document = Map.merge(@rfc7591_defaults, fields),
         :ok <- validate_client_id(url),
         :ok <- check(document["client_id"] == url, "client_id"),
         :ok <- validate_common(document),
         :ok <- validate_no_shared_secret(document) do
      validate_auth_methods(document)
    end
  end

  def validate_document(_document, _url), do: invalid("document")

  @doc """
  Checks that `url` can be used as a Client ID Metadata Document URL.

  It must be an absolute `https` URL with a path other than `/`, no `.` or `..`
  path segments, no fragment and no user information. A port is allowed. A
  query is allowed too, although the draft says a client identifier SHOULD NOT
  have one.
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
  `"native"` if every redirect URI uses loopback HTTP, and `"web"` otherwise.

  `token_endpoint_auth_method` defaults to `"none"`. With `"private_key_jwt"`,
  the request must carry `jwks` or `jwks_uri`, or the server has no key to
  verify the client's assertions with.
  """
  @spec registration_request(fields()) :: {:ok, map()} | {:error, Error.t()}
  def registration_request(fields) when is_map(fields) do
    request = Map.merge(@registration_defaults, stringify(fields))

    with :ok <- check(not Map.has_key?(request, "client_id"), "client_id"),
         :ok <- validate_common(request),
         :ok <- check(non_empty_string?(request["token_endpoint_auth_method"]), "token_endpoint_auth_method"),
         :ok <- check(request["token_endpoint_auth_method"] != "private_key_jwt" or has_keys?(request), "jwks") do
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
      validate_jwks(document)
    end
  end

  defp validate_redirect_uris([_ | _] = uris) do
    check(Enum.all?(uris, &redirect_uri?/1), "redirect_uris")
  end

  defp validate_redirect_uris(_uris), do: invalid("redirect_uris")

  # An allowlist, not a blocklist: `https` or loopback `http` (RFC 8252 section 7.3), as
  # MCP requires. Rules out private-use schemes, `javascript:`, `data:`, `file:` and the like.
  defp redirect_uri?(uri) when is_binary(uri) do
    case URI.new(uri) do
      {:ok, %URI{fragment: nil, userinfo: nil} = parsed} -> allowed_redirect?(parsed)
      _ -> false
    end
  end

  defp redirect_uri?(_uri), do: false

  defp allowed_redirect?(%URI{scheme: "https", host: host}), do: is_binary(host) and host != ""
  defp allowed_redirect?(%URI{scheme: "http", host: host}), do: host in @loopback_hosts
  defp allowed_redirect?(_uri), do: false

  # RFC 7591 section 2: `jwks` and `jwks_uri` must not both be present, and `jwks`
  # holds the client's public keys. A document is served publicly, so a private or
  # symmetric key in it would let anyone forge the client's assertions.
  defp validate_jwks(%{"jwks" => _, "jwks_uri" => _}), do: invalid("jwks")
  defp validate_jwks(%{"jwks" => jwks}), do: check(public_jwk_set?(jwks), "jwks")
  defp validate_jwks(_document), do: :ok

  # `jwks` is passed through as given, so every map in it is checked for names given
  # under both an atom and a string key, such as `"keys"` and `:keys`.
  defp public_jwk_set?(jwks) when is_map(jwks) do
    case unambiguous(jwks, "jwks") do
      {:ok, %{"keys" => [_ | _] = keys}} -> Enum.all?(keys, &public_jwk?/1)
      _ -> false
    end
  end

  defp public_jwk_set?(_jwks), do: false

  defp public_jwk?(key) when is_map(key) do
    case unambiguous(key, "jwks") do
      {:ok, key} ->
        non_empty_string?(key["kty"]) and key["kty"] != "oct" and
          not Enum.any?(@private_jwk_members, &Map.has_key?(key, &1)) and
          Enum.all?(Map.get(@public_jwk_members, key["kty"], []), &public_jwk_member?(&1, key[&1]))

      _ ->
        false
    end
  end

  defp public_jwk?(_key), do: false

  # Key types not listed in @public_jwk_members are only checked for private members.
  defp public_jwk_member?("crv", value), do: non_empty_string?(value)

  defp public_jwk_member?(_member, value) when is_binary(value) do
    match?({:ok, <<_, _::binary>>}, Base.url_decode64(value, padding: false))
  end

  defp public_jwk_member?(_member, _value), do: false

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
    with :ok <- check(not Enum.any?(@shared_secret_fields, &Map.has_key?(document, &1)), "client_secret"),
         :ok <- check(document["token_endpoint_auth_method"] not in @shared_secret_methods, "token_endpoint_auth_method") do
      methods = document["token_endpoint_auth_methods_supported"]

      check(
        not (is_list(methods) and Enum.any?(methods, &(&1 in @shared_secret_methods))),
        "token_endpoint_auth_methods_supported"
      )
    end
  end

  # Draft -03 section 5: the plural property is preferred; the singular, when present
  # alongside it, must be one of its values; with neither, the method is "none".
  defp validate_auth_methods(document) do
    singular = document["token_endpoint_auth_method"]

    with :ok <- check(is_nil(singular) or non_empty_string?(singular), "token_endpoint_auth_method"),
         {:ok, methods} <- declared_auth_methods(document),
         :ok <- check(is_nil(singular) or singular in methods, "token_endpoint_auth_method") do
      check("private_key_jwt" not in methods or has_keys?(document), "jwks")
    end
  end

  defp declared_auth_methods(%{"token_endpoint_auth_methods_supported" => methods}) do
    if string_list?(methods), do: {:ok, methods}, else: invalid("token_endpoint_auth_methods_supported")
  end

  defp declared_auth_methods(%{"token_endpoint_auth_method" => method}), do: {:ok, [method]}
  defp declared_auth_methods(_document), do: {:ok, ["none"]}

  defp has_keys?(document), do: Map.has_key?(document, "jwks") or Map.has_key?(document, "jwks_uri")

  defp application_type(redirect_uris) do
    if Enum.all?(redirect_uris, &native_redirect?/1), do: "native", else: "web"
  end

  defp native_redirect?(uri), do: match?(%URI{scheme: "http", host: host} when host in @loopback_hosts, URI.new!(uri))

  defp stringify(fields), do: Map.new(fields, fn {key, value} -> {to_string(key), value} end)

  # A string-keyed copy of `map`, unless a name appears under both an atom and a string
  # key: only one of the two values would be checked, while both would be encoded.
  defp unambiguous(map, field) do
    fields = stringify(map)
    if map_size(fields) == map_size(map), do: {:ok, fields}, else: invalid(field)
  end

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""
  defp string_list?(value), do: is_list(value) and value != [] and Enum.all?(value, &non_empty_string?/1)

  defp check(true, _field), do: :ok
  defp check(false, field), do: invalid(field)

  defp invalid(field), do: {:error, Error.transport(:invalid_client_metadata, %{field: field})}
end
