if Code.ensure_loaded?(Plug) do
  defmodule Anubis.AuthorizationServer.WellKnown do
    @moduledoc """
    Plug serving OAuth 2.0 Authorization Server Metadata (RFC 8414).

    Takes the options of `Anubis.AuthorizationServer.Metadata.build/1`, and builds
    the document once, when the plug is initialized:

        # Phoenix
        get "/.well-known/oauth-authorization-server", Anubis.AuthorizationServer.WellKnown,
          issuer: "https://auth.example.com",
          authorization_endpoint: "https://auth.example.com/authorize",
          token_endpoint: "https://auth.example.com/token"

    For an issuer with a path, such as `https://example.com/tenant`, RFC 8414
    places the document at `/.well-known/oauth-authorization-server/tenant`. MCP
    clients also try the OpenID Connect locations, which this plug can serve too.
    """

    @behaviour Plug

    import Plug.Conn

    alias Anubis.AuthorizationServer.Metadata

    @impl Plug
    def init(opts), do: opts |> Metadata.build!() |> JSON.encode!()

    @impl Plug
    def call(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, body)
    end
  end
end
