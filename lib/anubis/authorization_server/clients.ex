defmodule Anubis.AuthorizationServer.Clients do
  @moduledoc """
  Resolves the `client_id` of an authorization or token request.

  Call `resolve/3` from the authorization and token endpoints, then check the
  request's redirect URI with `Anubis.AuthorizationServer.Client.validate_redirect_uri/3`:

      with {:ok, client} <-
             Clients.resolve(issuer, params["client_id"],
               client_store: {MyApp.ClientStore, []},
               client_id_metadata_document: [
                 cache: {Anubis.AuthorizationServer.Cache.ETS, MyApp.ClientMetadataCache}
               ]
             ),
           :ok <- Client.validate_redirect_uri(client, params["redirect_uri"]) do
        render_consent(client)
      end

  The client store is asked first, so an operator can pre-register any client,
  including one with an `https` client ID. Otherwise an `https` client ID is
  resolved as a Client ID Metadata Document. Anything else is
  `:unknown_client`.
  """

  alias Anubis.AuthorizationServer.Client
  alias Anubis.AuthorizationServer.ClientIdMetadataDocument
  alias Anubis.MCP.Error

  @doc """
  Resolves `client_id` for the authorization server `issuer`.

  Options:

    * `:client_store` - `{module, opts}` implementing `Anubis.AuthorizationServer.ClientStore`.
    * `:client_id_metadata_document` - options for
      `Anubis.AuthorizationServer.ClientIdMetadataDocument.resolve/2`, or `false` to
      accept no Client ID Metadata Documents (default `[]`). `:issuer` is set for you.

  Errors carry `data.oauth_error` `"invalid_client"`.
  """
  @spec resolve(String.t(), term(), keyword()) :: {:ok, Client.t()} | {:error, Error.t()}
  def resolve(issuer, client_id, opts \\ [])

  def resolve(issuer, client_id, opts) when is_binary(client_id) and client_id != "" do
    case fetch_pre_registered(issuer, client_id, Keyword.get(opts, :client_store)) do
      {:ok, client} -> {:ok, client}
      {:error, _} = error -> error
      :error -> resolve_document(issuer, client_id, Keyword.get(opts, :client_id_metadata_document, []))
    end
  end

  def resolve(_issuer, _client_id, _opts), do: unknown_client()

  defp fetch_pre_registered(_issuer, _client_id, nil), do: :error

  defp fetch_pre_registered(issuer, client_id, {module, store_opts}) do
    case module.fetch_client(issuer, client_id, store_opts) do
      {:ok, metadata} -> metadata |> stringify() |> Map.put("client_id", client_id) |> Client.new(:pre_registered)
      :error -> :error
    end
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp resolve_document(_issuer, _client_id, false), do: unknown_client()

  defp resolve_document(issuer, client_id, cimd_opts) do
    if ClientIdMetadataDocument.url?(client_id) do
      ClientIdMetadataDocument.resolve(client_id, Keyword.put(cimd_opts, :issuer, issuer))
    else
      unknown_client()
    end
  end

  defp unknown_client do
    {:error, Error.transport(:unknown_client, %{oauth_error: "invalid_client", transient: false})}
  end
end
