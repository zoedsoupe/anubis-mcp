defmodule Anubis.AuthorizationServer.MetadataTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias Anubis.AuthorizationServer.Metadata
  alias Anubis.AuthorizationServer.WellKnown
  alias Anubis.Client.Authorization
  alias Anubis.Client.Authorization.Registration
  alias Anubis.MCP.Error

  @issuer "https://auth.example.com"

  defp opts(overrides \\ []) do
    Keyword.merge(
      [issuer: @issuer, authorization_endpoint: @issuer <> "/authorize", token_endpoint: @issuer <> "/token"],
      overrides
    )
  end

  test "builds MCP 2026-07-28 defaults" do
    assert {:ok, metadata} = Metadata.build(opts(scopes_supported: ["mcp"]))

    assert metadata == %{
             "issuer" => @issuer,
             "authorization_endpoint" => @issuer <> "/authorize",
             "token_endpoint" => @issuer <> "/token",
             "scopes_supported" => ["mcp"],
             "response_types_supported" => ["code"],
             "grant_types_supported" => ["authorization_code", "refresh_token"],
             "token_endpoint_auth_methods_supported" => ["none"],
             "code_challenge_methods_supported" => ["S256"],
             "client_id_metadata_document_supported" => true,
             "authorization_response_iss_parameter_supported" => true
           }
  end

  test "omits registration_endpoint unless given" do
    assert {:ok, metadata} = Metadata.build(opts())
    refute Map.has_key?(metadata, "registration_endpoint")

    assert {:ok, %{"registration_endpoint" => "https://auth.example.com/register"}} =
             Metadata.build(opts(registration_endpoint: @issuer <> "/register"))
  end

  test "merges extra fields, but not fields that are options" do
    assert {:ok, metadata} =
             Metadata.build(opts(extra: %{"ui_locales_supported" => ["en"], op_tos_uri: @issuer <> "/tos"}))

    assert metadata["ui_locales_supported"] == ["en"]
    assert metadata["op_tos_uri"] == @issuer <> "/tos"

    # An option passed through :extra would skip validation, or be silently overridden.
    for extra <- [
          %{"registration_endpoint" => "http://registration.example/register"},
          %{jwks_uri: "http://auth.example.com/jwks"},
          %{issuer: "https://evil.example"},
          %{"code_challenge_methods_supported" => ["plain"]}
        ] do
      assert {:error, %Error{reason: :invalid_authorization_server_metadata, data: %{field: "extra"}}} =
               Metadata.build(opts(extra: extra)),
             inspect(extra)
    end
  end

  test "requires S256 PKCE" do
    assert {:error,
            %Error{reason: :invalid_authorization_server_metadata, data: %{field: "code_challenge_methods_supported"}}} =
             Metadata.build(opts(code_challenge_methods_supported: ["plain"]))
  end

  test "requires iss in authorization responses when accepting CIMD (draft -03 section 7)" do
    assert {:error, %Error{data: %{field: "authorization_response_iss_parameter_supported"}}} =
             Metadata.build(opts(authorization_response_iss_parameter_supported: false))

    assert {:ok, %{"authorization_response_iss_parameter_supported" => false}} =
             Metadata.build(
               opts(authorization_response_iss_parameter_supported: false, client_id_metadata_document_supported: false)
             )
  end

  test "validates the issuer and endpoint URLs" do
    for {key, value} <- [
          issuer: "http://auth.example.com",
          issuer: "https://auth.example.com?tenant=a",
          issuer: "https://auth.example.com#x",
          token_endpoint: "http://auth.example.com/token",
          jwks_uri: "ftp://auth.example.com/jwks"
        ] do
      field = Atom.to_string(key)

      assert {:error, %Error{data: %{field: ^field}}} = Metadata.build(opts([{key, value}]))
    end

    assert {:error, %Error{data: %{errors: _}}} = Metadata.build(Keyword.delete(opts(), :token_endpoint))
    assert_raise ArgumentError, fn -> Metadata.build!(opts(issuer: "http://auth.example.com")) end
  end

  test "allows http on loopback only when asked" do
    local = [
      issuer: "http://localhost:4000",
      authorization_endpoint: "http://localhost:4000/a",
      token_endpoint: "http://localhost:4000/t"
    ]

    assert {:error, _} = Metadata.build(local)
    assert {:ok, %{"issuer" => "http://localhost:4000"}} = Metadata.build([{:allow_insecure_localhost, true} | local])
  end

  test "WellKnown serves the document" do
    conn = :get |> conn("/.well-known/oauth-authorization-server") |> WellKnown.call(WellKnown.init(opts()))

    assert conn.status == 200
    assert ["application/json" <> _] = get_resp_header(conn, "content-type")
    assert JSON.decode!(conn.resp_body)["client_id_metadata_document_supported"] == true
  end

  test "is accepted by Anubis client discovery, which then selects CIMD" do
    bypass = Bypass.open()
    base = "http://localhost:#{bypass.port}"

    server =
      Metadata.build!(
        issuer: base,
        authorization_endpoint: base <> "/authorize",
        token_endpoint: base <> "/token",
        registration_endpoint: base <> "/register",
        allow_insecure_localhost: true
      )

    Bypass.expect(bypass, "GET", "/.well-known/oauth-protected-resource/mcp", fn conn ->
      body = JSON.encode!(%{"resource" => base <> "/mcp", "authorization_servers" => [base]})
      conn |> put_resp_content_type("application/json") |> resp(200, body)
    end)

    Bypass.expect(bypass, "GET", "/.well-known/oauth-authorization-server", fn conn ->
      conn |> put_resp_content_type("application/json") |> resp(200, JSON.encode!(server))
    end)

    assert {:ok, metadata} = Authorization.discover(base <> "/mcp", allow_insecure_localhost: true)
    assert metadata.client_id_metadata_document_supported
    assert metadata.authorization_response_iss_parameter_supported

    assert {:ok, {:client_id_metadata_document, "https://app.example.com/client.json"}} =
             Registration.select(metadata, client_id_metadata_document: "https://app.example.com/client.json")
  end
end
