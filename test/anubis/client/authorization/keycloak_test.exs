defmodule Anubis.Client.Authorization.KeycloakTest do
  @moduledoc """
  End-to-end client registration against a real Keycloak.

  Excluded by default. Start Keycloak, then run only these tests:

      test/support/keycloak/start.sh
      mix test --only keycloak

  Requires Docker, openssl, and a Keycloak with the `cimd` and
  `resource-indicators` features (the nightly image at the time of writing;
  26.7.5 fails token requests that carry `resource`).
  """
  use ExUnit.Case, async: false

  alias Anubis.Client.Authorization
  alias Anubis.Client.Authorization.Challenge
  alias Anubis.Client.Authorization.ClientMetadata
  alias Anubis.Client.Authorization.Registration
  alias Anubis.Server.Authorization.JWTValidator

  @moduletag :keycloak
  @moduletag timeout: 120_000

  @document_host "host.docker.internal"

  defmodule Resource do
    @moduledoc false
    # Stands in for an MCP server and for the host serving client metadata documents.
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      config = :persistent_term.get(__MODULE__)

      case {conn.method, conn.request_path} do
        {"GET", "/.well-known/oauth-protected-resource/mcp"} ->
          json(conn, %{"resource" => config.mcp_url, "authorization_servers" => [config.issuer]})

        {"GET", "/mcp"} ->
          conn
          |> put_resp_header("www-authenticate", ~s(Bearer resource_metadata="#{config.resource_metadata}"))
          |> send_resp(401, "")

        {"GET", "/" <> name} when is_map_key(config.documents, name) ->
          json(conn, config.documents[name])

        _ ->
          send_resp(conn, 404, "")
      end
    end

    defp json(conn, body), do: conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(body))
  end

  setup_all do
    if not KeycloakHelper.available?() do
      raise "Keycloak is not reachable at #{KeycloakHelper.base_url()}. Start it with test/support/keycloak/start.sh"
    end

    http = start_server(:http, [])
    https = start_server(:https, ip: document_server_ip(), certfile: cert("cert.pem"), keyfile: cert("key.pem"))

    realm = "anubis-#{System.unique_integer([:positive])}"
    issuer = "#{KeycloakHelper.base_url()}/realms/#{realm}"
    mcp_url = "http://localhost:#{http}/mcp"
    document_url = "https://#{@document_host}:#{https}/client.json"
    mismatched_url = "https://#{@document_host}:#{https}/mismatched.json"
    redirect_uri = "http://127.0.0.1:#{http}/callback"

    {:ok, document} =
      ClientMetadata.document(document_url, %{client_name: "Anubis test client", redirect_uris: [redirect_uri]})

    # Registered before anything is provisioned, so a failure part-way through
    # setup_realm!/3 does not leave a half-configured realm in the container.
    on_exit(fn ->
      try do
        KeycloakHelper.delete_realm(realm)
      after
        :persistent_term.erase(Resource)
      end
    end)

    :persistent_term.put(Resource, %{
      issuer: issuer,
      mcp_url: mcp_url,
      resource_metadata: "http://localhost:#{http}/.well-known/oauth-protected-resource/mcp",
      # A valid document served from a URL other than its client_id.
      documents: %{"client.json" => document, "mismatched.json" => document}
    })

    KeycloakHelper.setup_realm!(realm, mcp_url, @document_host)

    %{
      issuer: issuer,
      mcp_url: mcp_url,
      document: document,
      document_url: document_url,
      mismatched_url: mismatched_url,
      redirect_uri: redirect_uri
    }
  end

  setup ctx do
    {:ok, probe} = KeycloakHelper.request(:get, ctx.mcp_url)
    challenge = Challenge.from_response(ctx.mcp_url, probe.status, probe.headers)
    {:ok, metadata} = Authorization.discover(ctx.mcp_url, challenge: challenge, allow_insecure_localhost: true)
    %{metadata: metadata}
  end

  test "discovers Keycloak's registration options from a 401 challenge", ctx do
    assert ctx.metadata.authorization_server == ctx.issuer
    assert "S256" in ctx.metadata.code_challenge_methods_supported
    assert ctx.metadata.client_id_metadata_document_supported
    assert ctx.metadata.authorization_response_iss_parameter_supported
    assert ctx.metadata.registration_endpoint == ctx.issuer <> "/clients-registrations/openid-connect"
  end

  test "authorizes with a client ID metadata document", ctx do
    assert {:ok, {:client_id_metadata_document, client_id} = selection} =
             Registration.select(ctx.metadata, client_id_metadata_document: ctx.document_url)

    refute Registration.deprecated?(selection)

    claims = authorize!(ctx, client_id)
    assert claims["azp"] == ctx.document_url
  end

  test "Keycloak and ClientMetadata both reject a document served from another URL", ctx do
    assert {:error, %{data: %{field: "client_id"}}} = ClientMetadata.validate_document(ctx.document, ctx.mismatched_url)

    # The two requests differ only in client_id, and the control reaches the login
    # form, so the 400 can only come from the document's client_id mismatch.
    assert {:ok, %{status: 200, body: login}} = authorization_request(ctx, ctx.document_url)
    assert login =~ "kc-form-login"

    assert {:ok, %{status: 400, body: rejection}} = authorization_request(ctx, ctx.mismatched_url)
    refute rejection =~ "kc-form-login"
  end

  test "registers dynamically and reuses the credentials for that issuer only", ctx do
    assert {:ok, {:dynamic_client_registration, endpoint} = selection} = Registration.select(ctx.metadata)
    assert Registration.deprecated?(selection)

    {:ok, request} =
      ClientMetadata.registration_request(%{client_name: "Anubis DCR client", redirect_uris: [ctx.redirect_uri]})

    assert request["application_type"] == "native"

    {:ok, resp} = KeycloakHelper.request(:post, endpoint, [{"content-type", "application/json"}], JSON.encode!(request))
    assert resp.status == 201, resp.body
    client_id = JSON.decode!(resp.body)["client_id"]

    assert authorize!(ctx, client_id)["azp"] == client_id

    clients = %{ctx.issuer => %{client_id: client_id}}
    opts = [pre_registered_clients: clients, client_id_metadata_document: ctx.document_url]
    assert {:ok, {:pre_registered, %{client_id: ^client_id}}} = Registration.select(ctx.metadata, opts)

    elsewhere = [pre_registered_clients: %{"https://other.example.com" => %{client_id: client_id}}]
    assert {:ok, {:dynamic_client_registration, _}} = Registration.select(ctx.metadata, elsewhere)

    assert authorize!(ctx, client_id)["azp"] == client_id
  end

  # The request KeycloakHelper.authorize/4 opens the flow with, without following it.
  defp authorization_request(ctx, client_id) do
    query =
      URI.encode_query(%{
        response_type: "code",
        client_id: client_id,
        redirect_uri: ctx.redirect_uri,
        scope: "openid",
        state: "state",
        code_challenge: String.duplicate("a", 43),
        code_challenge_method: "S256",
        resource: ctx.mcp_url
      })

    KeycloakHelper.request(:get, ctx.metadata.authorization_endpoint <> "?" <> query)
  end

  # Runs the flow with `resource`, then checks the token the way an Anubis MCP server would.
  defp authorize!(ctx, client_id) do
    assert {:ok, result} = KeycloakHelper.authorize(ctx.metadata, client_id, ctx.redirect_uri, ctx.mcp_url)
    assert result.callback["iss"] == ctx.metadata.authorization_server
    assert result.status == 200, inspect(result.token)

    validator = {JWTValidator, jwks_uri: ctx.issuer <> "/protocol/openid-connect/certs", issuer: ctx.issuer}
    assert {:ok, claims} = JWTValidator.validate_token(result.token["access_token"], %{validator: validator})
    assert :ok = Anubis.Server.Authorization.validate_audience(%{aud: claims["aud"]}, %{resource: ctx.mcp_url})
    claims
  end

  defp start_server(scheme, options) do
    ref = Module.concat(__MODULE__, scheme)
    {:ok, _} = apply(Plug.Cowboy, scheme, [Resource, [], Keyword.merge([ref: ref, ip: {127, 0, 0, 1}, port: 0], options)])
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    :ranch.get_port(ref)
  end

  # Keycloak fetches the metadata document from inside its container. Docker Desktop
  # forwards host.docker.internal to the host's loopback; on Linux it is the bridge
  # address (host-gateway), which a loopback-only listener would refuse.
  defp document_server_ip do
    case :os.type() do
      {:unix, :linux} -> {0, 0, 0, 0}
      _ -> {127, 0, 0, 1}
    end
  end

  defp cert(name) do
    path = Path.join(KeycloakHelper.cert_dir(), name)
    if not File.exists?(path), do: raise("Missing #{path}. Run test/support/keycloak/start.sh")
    path
  end
end
