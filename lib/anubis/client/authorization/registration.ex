defmodule Anubis.Client.Authorization.Registration do
  @moduledoc """
  Selects how an MCP client identifies itself to a discovered authorization server.

  MCP `2026-07-28` defines this priority order:

    1. Pre-registered client credentials for that authorization server.
    2. A Client ID Metadata Document, if the server advertises
       `client_id_metadata_document_supported`.
    3. Dynamic Client Registration, if the server has a `registration_endpoint`.
       Deprecated as of `2026-07-28`, and kept for backwards compatibility.
    4. Asking the user for client details.

  `select/2` applies steps 1 to 3 to metadata from
  `Anubis.Client.Authorization.discover/2`. When none applies it returns an
  error, and the host decides whether to ask the user:

      {:ok, metadata} = Authorization.discover("https://mcp.example.com/mcp")

      case Registration.select(metadata,
             pre_registered_clients: %{"https://auth.example.com" => %{client_id: "abc"}},
             client_id_metadata_document: "https://app.example.com/oauth/client.json"
           ) do
        {:ok, {:pre_registered, credentials}} -> credentials.client_id
        {:ok, {:client_id_metadata_document, client_id}} -> client_id
        {:ok, {:dynamic_client_registration, endpoint}} -> register(endpoint)
        {:error, %{reason: :client_registration_unavailable}} -> ask_user()
      end

  Pre-registered and dynamically registered credentials belong to the
  authorization server that issued them. They are looked up by the exact
  `issuer` in the metadata, and never reused for another issuer. Store
  credentials obtained through Dynamic Client Registration under that issuer
  too, and pass them back as `:pre_registered_clients`. A Client ID Metadata
  Document URL works with any authorization server that supports it.

  This module only decides. Performing the registration request, consent, PKCE
  and tokens remain the host's responsibility; `ClientMetadata` builds the
  documents involved.
  """

  alias Anubis.Client.Authorization.ClientMetadata
  alias Anubis.Client.Authorization.Metadata
  alias Anubis.MCP.Error

  @type credentials :: %{required(:client_id) => String.t(), optional(atom()) => term()}

  @type t ::
          {:pre_registered, credentials()}
          | {:client_id_metadata_document, client_id :: String.t()}
          | {:dynamic_client_registration, registration_endpoint :: String.t()}

  @doc """
  Selects a registration approach for `metadata`.

  Options:

    * `:pre_registered_clients` — credentials keyed by authorization server
      `issuer`. Each value is a map with at least a `:client_id` string; it is
      returned unchanged.
    * `:client_id_metadata_document` — the HTTPS URL where the host serves its
      Client ID Metadata Document. It is validated even when the authorization
      server does not support it, so that misconfiguration fails early.
    * `:dynamic_client_registration` — set to `false` to never select the
      deprecated Dynamic Client Registration (default `true`).

  Returns `{:error, error}` with reason `:client_registration_unavailable` and
  `data.authorization_server` when no approach applies, and reason
  `:invalid_client_metadata` or `:invalid_pre_registered_client` for invalid options.
  """
  @spec select(Metadata.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def select(%Metadata{authorization_server: issuer} = metadata, opts \\ []) do
    document_url = Keyword.get(opts, :client_id_metadata_document)

    with :ok <- validate_document_url(document_url),
         {:ok, credentials} <- pre_registered(Keyword.get(opts, :pre_registered_clients, %{}), issuer) do
      cond do
        credentials ->
          {:ok, {:pre_registered, credentials}}

        document_url && metadata.client_id_metadata_document_supported ->
          {:ok, {:client_id_metadata_document, document_url}}

        metadata.registration_endpoint && Keyword.get(opts, :dynamic_client_registration, true) ->
          {:ok, {:dynamic_client_registration, metadata.registration_endpoint}}

        true ->
          {:error, Error.transport(:client_registration_unavailable, %{authorization_server: issuer})}
      end
    end
  end

  @doc """
  Returns whether `selection` uses a registration approach deprecated by MCP `2026-07-28`.
  """
  @spec deprecated?(t()) :: boolean()
  def deprecated?({:dynamic_client_registration, _endpoint}), do: true
  def deprecated?(_selection), do: false

  defp validate_document_url(nil), do: :ok
  defp validate_document_url(url), do: ClientMetadata.validate_client_id(url)

  defp pre_registered(clients, issuer) when is_map(clients) do
    case Map.fetch(clients, issuer) do
      :error -> {:ok, nil}
      {:ok, %{client_id: id} = credentials} when is_binary(id) and id != "" -> {:ok, credentials}
      {:ok, _invalid} -> {:error, Error.transport(:invalid_pre_registered_client, %{authorization_server: issuer})}
    end
  end

  defp pre_registered(_clients, issuer) do
    {:error, Error.transport(:invalid_pre_registered_client, %{authorization_server: issuer})}
  end
end
