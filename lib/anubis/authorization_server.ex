defmodule Anubis.AuthorizationServer do
  @moduledoc """
  Opt-in helpers for an OAuth 2.1 authorization server that serves MCP clients.

  Anubis does not run an authorization server. These modules help a host
  application's own authorization server meet MCP `2026-07-28`, in particular for
  Client ID Metadata Documents, which the specification prefers to the now
  deprecated Dynamic Client Registration. Nothing here starts unless the host
  calls it or adds it to its supervision tree.

    * `Anubis.AuthorizationServer.Metadata` and `Anubis.AuthorizationServer.WellKnown` -
      RFC 8414 metadata advertising `client_id_metadata_document_supported`.
    * `Anubis.AuthorizationServer.Clients` - resolves a request's `client_id`, from
      an `Anubis.AuthorizationServer.ClientStore` of pre-registered clients (keyed
      by issuer) or as a Client ID Metadata Document.
    * `Anubis.AuthorizationServer.ClientIdMetadataDocument` - fetches, validates
      and caches documents, with a trust policy callback.
    * `Anubis.AuthorizationServer.Client` - the resolved client, with redirect URI
      validation and what the consent screen must show.
    * `Anubis.AuthorizationServer.SafeFetch` - SSRF-guarded fetching, also for
      URLs found in a document such as `jwks_uri` or `logo_uri`.
    * `Anubis.AuthorizationServer.Cache` and `Anubis.AuthorizationServer.Cache.ETS`.

  Consent, authorization codes, PKCE verification, tokens and the HTTP endpoints
  remain the host's responsibility.
  """

  alias Anubis.MCP.Error

  @doc """
  Maps an error from these modules to an OAuth error response for the token endpoint.

  Returns `{http_status, body}`: `503` for transient failures, `400` for
  `invalid_request` and `401` for `invalid_client`. On the authorization
  endpoint, do not redirect to the client on these errors; show them to the user.

      {status, body} = Anubis.AuthorizationServer.error_response(error)
      conn |> put_status(status) |> json(body)
  """
  @spec error_response(Error.t()) :: {pos_integer(), map()}
  def error_response(%Error{data: %{transient: true}} = error) do
    {503, %{"error" => "temporarily_unavailable", "error_description" => description(error)}}
  end

  def error_response(%Error{data: %{oauth_error: "invalid_request"}} = error) do
    {400, %{"error" => "invalid_request", "error_description" => description(error)}}
  end

  def error_response(%Error{} = error) do
    {401, %{"error" => "invalid_client", "error_description" => description(error)}}
  end

  defp description(%Error{reason: reason, data: %{field: field}}), do: "#{reason}: #{field}"
  defp description(%Error{reason: reason}), do: to_string(reason)
end
