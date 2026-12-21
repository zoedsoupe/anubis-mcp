defmodule Anubis.Server.Transport.StreamableHTTP.OriginValidationTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Anubis.Server.Registry
  alias Anubis.Server.Supervisor, as: ServerSupervisor
  alias Anubis.Server.Transport.StreamableHTTP.Plug, as: StreamableHTTPPlug

  setup do
    :persistent_term.put(
      {ServerSupervisor, StubServer, :session_config},
      %{registry_mod: Registry.None, task_supervisor: nil}
    )

    on_exit(fn ->
      :persistent_term.erase({ServerSupervisor, StubServer, :session_config})
    end)

    :ok
  end

  describe "Origin validation" do
    test "allows requests without an Origin header" do
      for method <- ["GET", "POST", "DELETE", "OPTIONS"] do
        conn =
          method
          |> conn("/mcp")
          |> put_req_header("accept", "application/json")
          |> StreamableHTTPPlug.call(StreamableHTTPPlug.init(server: StubServer))

        refute conn.status == 403
      end
    end

    test "rejects an invalid Origin on every method" do
      for method <- ["GET", "POST", "DELETE", "OPTIONS"] do
        conn =
          method
          |> conn("/mcp")
          |> put_req_header("origin", "https://evil.example")
          |> StreamableHTTPPlug.call(StreamableHTTPPlug.init(server: StubServer))

        assert conn.status == 403
        assert JSON.decode!(conn.resp_body) == %{"error" => "forbidden"}
      end
    end

    test "rejects an arbitrary matching Host and Origin under defaults (DNS rebinding)" do
      conn =
        :get
        |> conn("https://evil.example/mcp")
        |> put_req_header("origin", "HTTPS://EVIL.EXAMPLE:443")
        |> StreamableHTTPPlug.call(StreamableHTTPPlug.init(server: StubServer))

      assert conn.status == 403
    end

    test "allows the request's own origin only when :same_origin is explicitly configured" do
      opts = StreamableHTTPPlug.init(server: StubServer, allowed_origins: [:same_origin])

      conn =
        :get
        |> conn("https://www.example.com/mcp")
        |> put_req_header("origin", "HTTPS://WWW.EXAMPLE.COM:443")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 406
    end

    test "normalizes explicit default ports for an explicitly configured origin" do
      opts =
        StreamableHTTPPlug.init(
          server: StubServer,
          allowed_origins: ["https://app.example.com:443"]
        )

      conn =
        :get
        |> conn("https://www.example.com/mcp")
        |> put_req_header("origin", "https://APP.EXAMPLE.COM")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 406
    end

    test "allows an explicitly configured non-default port" do
      opts =
        StreamableHTTPPlug.init(
          server: StubServer,
          allowed_origins: ["https://app.example.com:8443"]
        )

      conn =
        :get
        |> conn("/mcp")
        |> put_req_header("origin", "https://app.example.com:8443")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 406
    end

    test "combines symbolic and explicit allowlist entries" do
      opts =
        StreamableHTTPPlug.init(
          server: StubServer,
          allowed_origins: [:same_origin, "https://app.example.com"]
        )

      for {url, origin} <- [
            {"https://mcp.example.com/mcp", "https://mcp.example.com"},
            {"/mcp", "https://app.example.com"}
          ] do
        conn =
          :get
          |> conn(url)
          |> put_req_header("origin", origin)
          |> StreamableHTTPPlug.call(opts)

        assert conn.status == 406, "expected #{origin} to be allowed"
      end

      conn =
        :get
        |> conn("/mcp")
        |> put_req_header("origin", "https://evil.example")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 403
    end

    test "rejects a configured origin with a different effective port or scheme" do
      opts =
        StreamableHTTPPlug.init(
          server: StubServer,
          allowed_origins: ["https://app.example.com"]
        )

      for origin <- ["https://app.example.com:444", "http://app.example.com"] do
        conn =
          :get
          |> conn("/mcp")
          |> put_req_header("origin", origin)
          |> StreamableHTTPPlug.call(opts)

        assert conn.status == 403
      end
    end

    test "allows loopback origins by default on any port" do
      for origin <- [
            "http://localhost:3000",
            "https://localhost",
            "http://127.0.0.1:5173",
            "http://127.42.0.1:8080",
            "http://[::1]:6274",
            "https://[0:0:0:0:0:0:0:1]:8443"
          ] do
        conn =
          :get
          |> conn("/mcp")
          |> put_req_header("origin", origin)
          |> StreamableHTTPPlug.call(StreamableHTTPPlug.init(server: StubServer))

        assert conn.status == 406, "expected #{origin} to be allowed"
      end
    end

    test "matches same-origin IPv6 addresses without substring comparison" do
      opts = StreamableHTTPPlug.init(server: StubServer, allowed_origins: [:same_origin])

      conn =
        :get
        |> conn("http://[::1]:4000/mcp")
        |> put_req_header("origin", "http://[0:0:0:0:0:0:0:1]:4000")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 406
    end

    test "allows explicitly configured IPv6 origins" do
      opts =
        StreamableHTTPPlug.init(
          server: StubServer,
          allowed_origins: ["https://[::1]:8443"]
        )

      conn =
        :get
        |> conn("/mcp")
        |> put_req_header("origin", "https://[0:0:0:0:0:0:0:1]:8443")
        |> StreamableHTTPPlug.call(opts)

      assert conn.status == 406
    end

    test "rejects spoofed lookalike hosts and ports" do
      opts =
        StreamableHTTPPlug.init(
          server: StubServer,
          allowed_origins: ["https://app.example.com"]
        )

      for origin <- [
            "https://app.example.com.evil.example",
            "https://evil.app.example.com",
            "https://app.example.com@evil.example",
            "https://app.example.com:443.evil.example",
            "https://app.example.co",
            "https://app.example.com.evil"
          ] do
        conn =
          :get
          |> conn("/mcp")
          |> put_req_header("origin", origin)
          |> StreamableHTTPPlug.call(opts)

        assert conn.status == 403, "expected #{origin} to be rejected"
      end
    end

    test "rejects null, malformed, repeated, and multiple Origin values" do
      opts = StreamableHTTPPlug.init(server: StubServer)

      for origin <- [
            "null",
            "",
            "not a url",
            "http://",
            "http://localhost:99999",
            "http://[::1",
            "https://example.com/path",
            "https://example.com?query=1",
            "https://example.com#fragment",
            "https://user@example.com",
            "https://example.com,https://evil.example",
            "https://example.com https://evil.example"
          ] do
        conn =
          :get
          |> conn("/mcp")
          |> put_req_header("origin", origin)
          |> StreamableHTTPPlug.call(opts)

        assert conn.status == 403, "expected #{inspect(origin)} to be rejected"
      end

      conn = conn(:get, "/mcp")

      conn = %{
        conn
        | req_headers:
            conn.req_headers ++
              [{"origin", "https://app.example.com"}, {"origin", "https://app.example.com"}]
      }

      assert StreamableHTTPPlug.call(conn, opts).status == 403
    end

    test "rejects an invalid Origin before dispatching a stateless request" do
      conn =
        :post
        |> conn("/mcp", "{}")
        |> put_req_header("accept", "application/json, text/event-stream")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", "2026-07-28")
        |> put_req_header("mcp-method", "server/discover")
        |> put_req_header("origin", "https://evil.example")
        |> StreamableHTTPPlug.call(StreamableHTTPPlug.init(server: StubServer))

      assert conn.status == 403
    end

    test "also validates Origin on the well-known metadata path" do
      conn =
        :get
        |> conn("/.well-known/oauth-protected-resource")
        |> put_req_header("origin", "null")
        |> StreamableHTTPPlug.call(StreamableHTTPPlug.init(server: StubServer))

      assert conn.status == 403
    end

    test "raises for malformed allowlist entries" do
      assert_raise ArgumentError, ~r/:allowed_origins/, fn ->
        StreamableHTTPPlug.init(server: StubServer, allowed_origins: ["https://app.example.com/path"])
      end

      assert_raise ArgumentError, ~r/:allowed_origins/, fn ->
        StreamableHTTPPlug.init(server: StubServer, allowed_origins: :anything)
      end
    end
  end
end
