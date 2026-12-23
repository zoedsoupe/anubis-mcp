defmodule Anubis.AuthorizationServer.ClientTest do
  use ExUnit.Case, async: true

  alias Anubis.AuthorizationServer.Client
  alias Anubis.MCP.Error

  defp client(redirect_uris) do
    {:ok, client} =
      Client.new(
        %{client_id: "https://app.example.com/client.json", redirect_uris: redirect_uris},
        :client_id_metadata_document
      )

    client
  end

  describe "validate_redirect_uri/3" do
    test "accepts an exact match" do
      client = client(["https://app.example.com/callback", "https://app.example.com/other?x=1"])
      assert :ok = Client.validate_redirect_uri(client, "https://app.example.com/callback")
      assert :ok = Client.validate_redirect_uri(client, "https://app.example.com/other?x=1")
    end

    test "rejects anything but an exact match for non-loopback URIs" do
      client = client(["https://app.example.com/callback"])

      for uri <- [
            "https://app.example.com/callback/",
            "https://app.example.com/Callback",
            "https://APP.example.com/callback",
            "https://app.example.com:443/callback",
            "https://app.example.com:8443/callback",
            "https://app.example.com/callback?x=1",
            "https://app.example.com/callback#x",
            "https://evil.example/callback",
            "http://app.example.com/callback",
            nil
          ] do
        assert {:error, %Error{reason: :invalid_redirect_uri, data: %{oauth_error: "invalid_request"}}} =
                 Client.validate_redirect_uri(client, uri)
      end
    end

    test "allows any port on loopback http redirect URIs (RFC 8252)" do
      client = client(["http://127.0.0.1/callback", "http://localhost:3000/callback", "http://[::1]/cb"])

      assert :ok = Client.validate_redirect_uri(client, "http://127.0.0.1:51234/callback")
      assert :ok = Client.validate_redirect_uri(client, "http://localhost:4000/callback")
      assert :ok = Client.validate_redirect_uri(client, "http://[::1]:9999/cb")

      for uri <- [
            "http://127.0.0.1:51234/other",
            "https://127.0.0.1:51234/callback",
            "http://127.0.0.2:51234/callback",
            "http://localhost:4000/callback?x=1",
            "http://user@localhost:4000/callback",
            "http://localhost:4000/callback#frag"
          ] do
        assert {:error, %Error{reason: :invalid_redirect_uri}} = Client.validate_redirect_uri(client, uri)
      end

      assert {:error, _} =
               Client.validate_redirect_uri(client, "http://localhost:4000/callback", loopback_any_port: false)

      assert :ok = Client.validate_redirect_uri(client, "http://localhost:3000/callback", loopback_any_port: false)
    end
  end

  test "defaults the token endpoint auth method by source" do
    metadata = %{client_id: "c", redirect_uris: ["https://app.example.com/cb"]}

    # RFC 7591 default: a stored registration without a method is not a public client.
    assert {:ok, %Client{token_endpoint_auth_method: "client_secret_basic"}} = Client.new(metadata, :pre_registered)
    assert {:ok, %Client{token_endpoint_auth_method: "none"}} = Client.new(metadata, :client_id_metadata_document)

    for source <- [:pre_registered, :client_id_metadata_document] do
      assert {:ok, %Client{token_endpoint_auth_method: "none"}} =
               Client.new(Map.put(metadata, :token_endpoint_auth_method, "none"), source)

      assert {:ok, %Client{token_endpoint_auth_method: "private_key_jwt"}} =
               Client.new(metadata, source, token_endpoint_auth_method: "private_key_jwt")
    end
  end

  test "flags clients whose redirect URIs are all on loopback hosts" do
    assert client(["http://127.0.0.1:3000/cb", "http://localhost/cb", "http://[::1]/cb"]).localhost_only?
    refute client(["http://127.0.0.1:3000/cb", "https://app.example.com/cb"]).localhost_only?
  end

  test "exposes hostnames for the consent screen" do
    client = client(["https://app.example.com/cb"])
    assert Client.client_id_host(client) == "app.example.com"
    assert Client.redirect_uri_host("http://127.0.0.1:3000/cb") == "127.0.0.1"
    assert Client.client_id_host(%{client | client_id: "opaque-id"}) == nil
  end
end
