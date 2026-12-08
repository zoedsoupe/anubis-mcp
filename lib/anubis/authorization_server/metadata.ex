defmodule Anubis.AuthorizationServer.Metadata do
  @moduledoc """
  Builds OAuth 2.0 Authorization Server Metadata (RFC 8414) for an MCP
  authorization server.

      {:ok, metadata} =
        Metadata.build(
          issuer: "https://auth.example.com",
          authorization_endpoint: "https://auth.example.com/authorize",
          token_endpoint: "https://auth.example.com/token",
          scopes_supported: ["mcp:tools"]
        )

  Serve the result as JSON at the issuer's well-known location, for example with
  `Anubis.AuthorizationServer.WellKnown`.

  Defaults follow MCP `2026-07-28`:

    * `client_id_metadata_document_supported` is `true`;
    * `code_challenge_methods_supported` is `["S256"]`. MCP clients refuse servers
      that do not advertise `S256`, so a list without it is rejected;
    * `authorization_response_iss_parameter_supported` is `true`: your
      authorization responses, including error responses, must carry `iss`
      (RFC 9207). `draft-ietf-oauth-client-id-metadata-document-03` makes `iss`
      mandatory when Client ID Metadata Documents are accepted, so setting it to
      `false` is refused unless `client_id_metadata_document_supported` is `false` too;
    * `response_types_supported` is `["code"]`, `grant_types_supported`
      `["authorization_code", "refresh_token"]`, and
      `token_endpoint_auth_methods_supported` `["none"]`.

  `registration_endpoint` is omitted unless given: Dynamic Client Registration is
  deprecated as of `2026-07-28`.
  """

  import Peri

  alias Anubis.Client.Authorization.URL
  alias Anubis.MCP.Error

  @url_fields [
    :authorization_endpoint,
    :token_endpoint,
    :registration_endpoint,
    :jwks_uri,
    :revocation_endpoint,
    :introspection_endpoint,
    :service_documentation
  ]

  # Every metadata field that is an option, and so is validated or defaulted here.
  @option_fields ~w(
    issuer authorization_endpoint token_endpoint registration_endpoint jwks_uri
    revocation_endpoint introspection_endpoint service_documentation scopes_supported
    response_types_supported grant_types_supported token_endpoint_auth_methods_supported
    code_challenge_methods_supported client_id_metadata_document_supported
    authorization_response_iss_parameter_supported
  )

  defschema(:options_schema, [
    {:issuer, {:required, :string}},
    {:authorization_endpoint, {:required, :string}},
    {:token_endpoint, {:required, :string}},
    {:registration_endpoint, :string},
    {:jwks_uri, :string},
    {:revocation_endpoint, :string},
    {:introspection_endpoint, :string},
    {:service_documentation, :string},
    {:scopes_supported, {:list, :string}},
    {:response_types_supported, {{:list, :string}, {:default, ["code"]}}},
    {:grant_types_supported, {{:list, :string}, {:default, ["authorization_code", "refresh_token"]}}},
    {:token_endpoint_auth_methods_supported, {{:list, :string}, {:default, ["none"]}}},
    {:code_challenge_methods_supported, {{:list, :string}, {:default, ["S256"]}}},
    {:client_id_metadata_document_supported, {:boolean, {:default, true}}},
    {:authorization_response_iss_parameter_supported, {:boolean, {:default, true}}},
    {:extra, {:map, {:default, %{}}}},
    {:allow_insecure_localhost, {:boolean, {:default, false}}}
  ])

  @doc """
  Builds the metadata document, with string keys.

  Takes the RFC 8414 fields as options (`:issuer`, `:authorization_endpoint` and
  `:token_endpoint` are required), and `:extra`, a map of further fields. A field
  that is an option must be passed as one, where it is validated: `:extra` is
  rejected if it contains it, for example a `registration_endpoint`.

  The issuer must be an `https` URL without query or fragment, and every endpoint
  an `https` URL. Pass `allow_insecure_localhost: true` to allow `http` on
  loopback hosts in development.
  """
  @spec build(keyword()) :: {:ok, map()} | {:error, Error.t()}
  def build(opts) when is_list(opts) do
    with {:ok, opts} <- parse(opts),
         extra = stringify(opts[:extra]),
         :ok <- check(not Enum.any?(@option_fields, &Map.has_key?(extra, &1)), :extra),
         :ok <- validate_issuer(opts),
         :ok <- validate_urls(opts),
         :ok <- check("S256" in opts[:code_challenge_methods_supported], :code_challenge_methods_supported),
         :ok <-
           check(
             opts[:authorization_response_iss_parameter_supported] or not opts[:client_id_metadata_document_supported],
             :authorization_response_iss_parameter_supported
           ) do
      metadata =
        opts
        |> Keyword.drop([:extra, :allow_insecure_localhost])
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

      {:ok, Map.merge(extra, metadata)}
    end
  end

  @doc "Like `build/1`, but raises `ArgumentError` on invalid options."
  @spec build!(keyword()) :: map()
  def build!(opts) do
    case build(opts) do
      {:ok, metadata} -> metadata
      {:error, error} -> raise ArgumentError, "invalid authorization server metadata: #{inspect(error.data)}"
    end
  end

  defp parse(opts) do
    case options_schema(opts) do
      {:ok, opts} -> {:ok, opts}
      {:error, errors} -> {:error, Error.transport(:invalid_authorization_server_metadata, %{errors: errors})}
    end
  end

  defp validate_issuer(opts) do
    issuer = opts[:issuer]

    valid =
      URL.validate(issuer, opts) == :ok and
        match?({:ok, %URI{query: nil, fragment: nil}}, URI.new(issuer))

    check(valid, :issuer)
  end

  defp validate_urls(opts) do
    case Enum.find(@url_fields, &(opts[&1] && URL.validate(opts[&1], opts) != :ok)) do
      nil -> :ok
      field -> check(false, field)
    end
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp check(true, _field), do: :ok

  defp check(false, field) do
    {:error, Error.transport(:invalid_authorization_server_metadata, %{field: Atom.to_string(field)})}
  end
end
