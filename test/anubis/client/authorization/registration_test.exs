defmodule Anubis.Client.Authorization.RegistrationTest do
  use ExUnit.Case, async: true

  alias Anubis.Client.Authorization.Metadata
  alias Anubis.Client.Authorization.Registration

  @issuer "https://auth.example.com"
  @document_url "https://app.example.com/oauth/client.json"

  defp metadata(overrides \\ []) do
    struct!(
      %Metadata{
        mcp_url: "https://mcp.example.com/mcp",
        resource: "https://mcp.example.com/mcp",
        resource_metadata_uri: "https://mcp.example.com/.well-known/oauth-protected-resource/mcp",
        authorization_server: @issuer,
        authorization_endpoint: @issuer <> "/authorize",
        token_endpoint: @issuer <> "/token",
        registration_endpoint: @issuer <> "/register",
        client_id_metadata_document_supported: true
      },
      overrides
    )
  end

  defp all_options do
    [pre_registered_clients: %{@issuer => %{client_id: "static"}}, client_id_metadata_document: @document_url]
  end

  test "prefers pre-registered credentials for the issuer" do
    assert {:ok, {:pre_registered, %{client_id: "static"}}} = Registration.select(metadata(), all_options())
  end

  test "returns pre-registered credentials unchanged" do
    credentials = %{client_id: "static", client_secret: "secret", application_type: "native"}
    opts = [pre_registered_clients: %{@issuer => credentials}]
    assert {:ok, {:pre_registered, ^credentials}} = Registration.select(metadata(), opts)
  end

  test "never reuses credentials registered with a different issuer" do
    opts = [pre_registered_clients: %{"https://other.example.com" => %{client_id: "other"}}]
    assert {:ok, {:dynamic_client_registration, _}} = Registration.select(metadata(), opts)
  end

  test "matches the issuer exactly, without normalizing a trailing slash" do
    opts = [pre_registered_clients: %{(@issuer <> "/") => %{client_id: "slash"}}]
    assert {:ok, {:dynamic_client_registration, _}} = Registration.select(metadata(), opts)
  end

  test "uses a client ID metadata document when the server supports it" do
    opts = Keyword.delete(all_options(), :pre_registered_clients)
    assert {:ok, {:client_id_metadata_document, @document_url}} = Registration.select(metadata(), opts)
  end

  test "falls back to dynamic client registration when the server does not support documents" do
    opts = [client_id_metadata_document: @document_url]
    meta = metadata(client_id_metadata_document_supported: false)
    assert {:ok, {:dynamic_client_registration, endpoint}} = Registration.select(meta, opts)
    assert endpoint == @issuer <> "/register"
  end

  test "marks dynamic client registration as deprecated" do
    {:ok, selection} = Registration.select(metadata(client_id_metadata_document_supported: false))
    assert Registration.deprecated?(selection)
    refute Registration.deprecated?({:client_id_metadata_document, @document_url})
    refute Registration.deprecated?({:pre_registered, %{client_id: "static"}})
  end

  test "hosts can opt out of dynamic client registration" do
    meta = metadata(client_id_metadata_document_supported: false)
    opts = [dynamic_client_registration: false]
    assert {:error, %{reason: :client_registration_unavailable}} = Registration.select(meta, opts)
  end

  test "reports when no approach applies, so the host can ask the user" do
    meta = metadata(client_id_metadata_document_supported: false, registration_endpoint: nil)
    assert {:error, error} = Registration.select(meta, client_id_metadata_document: @document_url)
    assert error.reason == :client_registration_unavailable
    assert error.data.authorization_server == @issuer
  end

  test "rejects an invalid metadata document URL even when it would not be used" do
    for url <- ["http://app.example.com/client.json", "https://app.example.com", "https://app.example.com/./c.json"] do
      opts = [client_id_metadata_document: url, pre_registered_clients: %{@issuer => %{client_id: "static"}}]
      assert {:error, %{reason: :invalid_client_metadata}} = Registration.select(metadata(), opts)
    end
  end

  test "rejects pre-registered credentials without a client_id" do
    opts = [pre_registered_clients: %{@issuer => %{"client_id" => "string-key"}}]
    assert {:error, %{reason: :invalid_pre_registered_client}} = Registration.select(metadata(), opts)

    assert {:error, %{reason: :invalid_pre_registered_client}} =
             Registration.select(metadata(), pre_registered_clients: [])
  end
end
