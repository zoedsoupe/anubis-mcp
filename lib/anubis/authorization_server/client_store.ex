defmodule Anubis.AuthorizationServer.ClientStore do
  @moduledoc """
  Behaviour for an authorization server's pre-registered clients.

  Pre-registered credentials belong to the authorization server that issued them,
  so lookups are keyed by `issuer` as well as `client_id`. A server that hosts
  several issuers (tenants) must never return one issuer's client for another.

      defmodule MyApp.ClientStore do
        @behaviour Anubis.AuthorizationServer.ClientStore

        @impl true
        def fetch_client(issuer, client_id, _opts) do
          case MyApp.Repo.get_by(MyApp.OAuthClient, issuer: issuer, client_id: client_id) do
            nil -> :error
            client -> {:ok, %{client_id: client.client_id, redirect_uris: client.redirect_uris}}
          end
        end
      end

  The returned map needs `client_id` and a non-empty `redirect_uris` list, and may
  carry any other RFC 7591 field, with atom or string keys. Clients registered
  through the deprecated Dynamic Client Registration belong here too.

  A client without `token_endpoint_auth_method` authenticates with
  `client_secret_basic`, the RFC 7591 default. Store `"none"` for public clients.

  A store may also hold `https` client IDs: the Client ID Metadata Document draft
  allows associating a client identifier URL with metadata by other means. Those
  are returned as pre-registered clients without a fetch. Client IDs the server
  issues itself should never start with `https://`.
  """

  @doc """
  Returns the client registered with `issuer` under `client_id`, or `:error`.
  """
  @callback fetch_client(issuer :: String.t(), client_id :: String.t(), opts :: keyword()) :: {:ok, map()} | :error
end
