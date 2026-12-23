defmodule Anubis.AuthorizationServer.ClientsTest do
  use ExUnit.Case, async: true

  alias Anubis.AuthorizationServer
  alias Anubis.AuthorizationServer.Client
  alias Anubis.AuthorizationServer.Clients
  alias Anubis.MCP.Error

  @issuer "https://auth.example.com"
  @other_issuer "https://auth.example.com/tenant-b"
  @url "https://app.example.com/oauth/client.json"

  defmodule Store do
    @moduledoc false
    @behaviour Anubis.AuthorizationServer.ClientStore

    @clients %{
      {"https://auth.example.com", "static-client"} => %{
        client_id: "static-client",
        client_name: "Static",
        redirect_uris: ["https://static.example.com/callback"],
        token_endpoint_auth_method: "client_secret_basic"
      },
      {"https://auth.example.com", "https://partner.example.com/client.json"} => %{
        "redirect_uris" => ["https://partner.example.com/callback"]
      },
      {"https://auth.example.com", "broken"} => %{client_id: "broken"}
    }

    @impl true
    def fetch_client(issuer, client_id, opts) do
      send(Keyword.fetch!(opts, :test), {:store_lookup, issuer, client_id})
      Map.fetch(@clients, {issuer, client_id})
    end
  end

  defp store, do: {Store, test: self()}

  defp document_opts(document \\ nil) do
    [
      fetch: fn url, _opts ->
        send(self(), {:fetched, url})

        doc =
          document || %{"client_id" => url, "client_name" => "CIMD", "redirect_uris" => ["https://app.example.com/cb"]}

        {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: JSON.encode!(doc)}}
      end
    ]
  end

  test "resolves pre-registered clients by issuer and client_id" do
    assert {:ok, %Client{} = client} = Clients.resolve(@issuer, "static-client", client_store: store())
    assert client.source == :pre_registered
    assert client.trust == :trusted
    assert client.token_endpoint_auth_method == "client_secret_basic"
    assert client.redirect_uris == ["https://static.example.com/callback"]

    # A stored registration without a method keeps the RFC 7591 default.
    assert {:ok, %Client{token_endpoint_auth_method: "client_secret_basic"}} =
             Clients.resolve(@issuer, "https://partner.example.com/client.json", client_store: store())

    assert_received {:store_lookup, @issuer, "static-client"}
  end

  test "never resolves a pre-registered client for another issuer" do
    assert {:error, %Error{reason: :unknown_client, data: %{oauth_error: "invalid_client"}}} =
             Clients.resolve(@other_issuer, "static-client", client_store: store())
  end

  test "prefers a pre-registered https client ID over fetching its document" do
    opts = [client_store: store(), client_id_metadata_document: [fetch: fn _, _ -> flunk("must not fetch") end]]

    assert {:ok, %Client{source: :pre_registered, client_id: "https://partner.example.com/client.json"}} =
             Clients.resolve(@issuer, "https://partner.example.com/client.json", opts)
  end

  test "resolves https client IDs as Client ID Metadata Documents" do
    opts = [client_store: store(), client_id_metadata_document: document_opts()]

    assert {:ok, %Client{source: :client_id_metadata_document, client_id: @url}} = Clients.resolve(@issuer, @url, opts)
    assert_received {:store_lookup, @issuer, @url}
    assert_received {:fetched, @url}
  end

  test "rejects a client ID equal to the issuer" do
    assert {:error, %Error{reason: :invalid_client_id}} =
             Clients.resolve(@issuer <> "/client", @issuer <> "/client", client_id_metadata_document: document_opts())
  end

  test "can disable Client ID Metadata Documents" do
    assert {:error, %Error{reason: :unknown_client}} =
             Clients.resolve(@issuer, @url, client_id_metadata_document: false)
  end

  test "rejects unknown, empty and non-string client IDs" do
    for client_id <- ["unknown", "", nil, 123] do
      assert {:error, %Error{reason: :unknown_client}} = Clients.resolve(@issuer, client_id, client_store: store())
    end
  end

  test "rejects a pre-registered client without redirect URIs" do
    assert {:error, %Error{reason: :invalid_client_metadata}} = Clients.resolve(@issuer, "broken", client_store: store())
  end

  describe "error_response/1" do
    test "maps errors to OAuth responses" do
      {:error, unknown} = Clients.resolve(@issuer, "unknown")

      assert {401, %{"error" => "invalid_client", "error_description" => "unknown_client"}} =
               AuthorizationServer.error_response(unknown)

      transient = Error.transport(:fetch_timeout, %{oauth_error: "invalid_client", transient: true})
      assert {503, %{"error" => "temporarily_unavailable"}} = AuthorizationServer.error_response(transient)

      {:ok, client} = Clients.resolve(@issuer, "static-client", client_store: store())
      {:error, redirect} = Client.validate_redirect_uri(client, "https://evil.example/cb")
      assert {400, %{"error" => "invalid_request"}} = AuthorizationServer.error_response(redirect)
    end
  end
end
