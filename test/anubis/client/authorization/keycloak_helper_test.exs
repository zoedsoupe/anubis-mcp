defmodule Anubis.Client.Authorization.KeycloakHelperTest do
  # Runs without Keycloak: checks the callback validation that KeycloakHelper.authorize/4
  # applies before it redeems the code, so a bad `iss` never reaches the token endpoint.
  use ExUnit.Case, async: true

  alias Anubis.Client.Authorization.Metadata

  @issuer "https://auth.example.com/realms/mcp"
  @state "s"

  setup do
    metadata = %Metadata{
      mcp_url: "https://mcp.example.com/mcp",
      resource: "https://mcp.example.com/mcp",
      resource_metadata_uri: "https://mcp.example.com/.well-known/oauth-protected-resource",
      authorization_server: @issuer,
      authorization_endpoint: @issuer <> "/auth",
      token_endpoint: @issuer <> "/token",
      authorization_response_iss_parameter_supported: true
    }

    %{metadata: metadata}
  end

  test "accepts a matching issuer and state", %{metadata: metadata} do
    assert {:ok, "c"} = KeycloakHelper.validate_callback(callback(), @state, metadata)
  end

  test "rejects a mismatched issuer, compared exactly", %{metadata: metadata} do
    for iss <- ["https://evil.example.com/realms/mcp", @issuer <> "/", String.upcase(@issuer)] do
      assert {:error, :issuer_mismatch} = KeycloakHelper.validate_callback(callback(%{"iss" => iss}), @state, metadata)
    end
  end

  test "requires iss when the server advertises it", %{metadata: metadata} do
    params = Map.delete(callback(), "iss")
    assert {:error, :missing_iss} = KeycloakHelper.validate_callback(params, @state, metadata)

    metadata = %{metadata | authorization_response_iss_parameter_supported: false}
    assert {:ok, "c"} = KeycloakHelper.validate_callback(params, @state, metadata)
  end

  test "checks iss on error responses before reporting the error", %{metadata: metadata} do
    error = %{"error" => "access_denied", "state" => @state}

    assert {:error, :issuer_mismatch} =
             KeycloakHelper.validate_callback(Map.put(error, "iss", "https://evil.example.com"), @state, metadata)

    assert {:error, :missing_iss} = KeycloakHelper.validate_callback(error, @state, metadata)

    assert {:error, {:authorization_error, "access_denied"}} =
             KeycloakHelper.validate_callback(Map.put(error, "iss", @issuer), @state, metadata)
  end

  test "rejects a state mismatch and a missing code", %{metadata: metadata} do
    assert {:error, :state_mismatch} = KeycloakHelper.validate_callback(callback(), "other", metadata)
    assert {:error, :missing_code} = KeycloakHelper.validate_callback(Map.delete(callback(), "code"), @state, metadata)
  end

  defp callback(overrides \\ %{}), do: Map.merge(%{"code" => "c", "state" => @state, "iss" => @issuer}, overrides)
end
