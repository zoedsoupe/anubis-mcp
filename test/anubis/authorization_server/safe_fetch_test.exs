defmodule Anubis.AuthorizationServer.SafeFetchTest do
  use ExUnit.Case, async: true

  alias Anubis.AuthorizationServer.SafeFetch
  alias Anubis.MCP.Error
  alias Anubis.Test.TLSDocumentServer

  defp start(handler) do
    server = TLSDocumentServer.start(handler)

    opts = [
      allow_loopback: true,
      resolver: fn "client.test" -> {:ok, [{127, 0, 0, 1}]} end,
      transport_opts: [cacerts: server.cacerts]
    ]

    {server, opts}
  end

  defp json(body), do: {200, [{"content-type", "application/json"}], body}

  test "fetches over TLS, verifying the certificate for the URL's host" do
    {server, opts} = start(fn _ -> json(~s({"ok":true})) end)

    assert {:ok, %{status: 200, body: ~s({"ok":true}), headers: headers}} =
             SafeFetch.get(server.url <> "/client.json?v=1", opts)

    assert {"content-type", "application/json"} in headers
    assert_received {:tls_document_request, request}
    assert request.path == "/client.json?v=1"
    assert request.sni == "client.test"
    assert request.headers["host"] =~ "client.test"
    assert request.headers["accept"] == "application/json"
    refute Map.has_key?(request.headers, "cookie")
    refute Map.has_key?(request.headers, "authorization")
  end

  test "fails when the certificate does not match the URL's host" do
    {server, opts} = start(fn _ -> json("{}") end)
    opts = Keyword.put(opts, :resolver, fn "other.test" -> {:ok, [{127, 0, 0, 1}]} end)
    url = "https://other.test:#{server.port}/client.json"

    assert {:error, %Error{reason: :fetch_failed, data: %{transient: true}}} = SafeFetch.get(url, opts)
  end

  test "does not follow redirects" do
    {server, opts} = start(fn _ -> {302, [{"location", "https://169.254.169.254/"}], ""} end)

    assert {:ok, %{status: 302}} = SafeFetch.get(server.url <> "/client.json", opts)
    assert_received {:tls_document_request, _}
    refute_received {:tls_document_request, _}
  end

  test "returns only the final response's headers after an informational response" do
    {server, opts} =
      start(fn _ ->
        {:raw,
         [
           "HTTP/1.1 103 Early Hints\r\ncontent-type: text/html\r\nlink: </style.css>; rel=preload\r\n\r\n",
           "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}"
         ]}
      end)

    assert {:ok, %{status: 200, body: "{}", headers: headers}} = SafeFetch.get(server.url <> "/client.json", opts)
    assert headers == [{"content-type", "application/json"}, {"content-length", "2"}]
  end

  test "refuses loopback addresses unless allowed" do
    {server, opts} = start(fn _ -> json("{}") end)
    opts = Keyword.delete(opts, :allow_loopback)

    assert {:error, %Error{reason: :forbidden_address, data: %{address: "127.0.0.1", transient: false}}} =
             SafeFetch.get(server.url <> "/client.json", opts)

    refute_received {:tls_document_request, _}
  end

  test "refuses a host when any resolved address is special-use" do
    resolver = fn "client.test" -> {:ok, [{93, 184, 215, 14}, {10, 0, 0, 1}]} end

    assert {:error, %Error{reason: :forbidden_address, data: %{address: "10.0.0.1"}}} =
             SafeFetch.get("https://client.test/client.json", resolver: resolver)
  end

  test "refuses special-use IP literals without resolving" do
    resolver = fn _ -> flunk("must not resolve an IP literal") end

    for url <- ["https://169.254.169.254/latest", "https://[::1]/client.json", "https://[::ffff:10.0.0.1]/x"] do
      assert {:error, %Error{reason: :forbidden_address}} = SafeFetch.get(url, resolver: resolver)
    end
  end

  test "accepts only https URLs without user information" do
    for url <- ["http://client.test/x", "https://user@client.test/x", "file:///etc/passwd", "https:///x", "nope", nil] do
      assert {:error, %Error{reason: :invalid_fetch_url, data: %{transient: false}}} = SafeFetch.get(url)
    end
  end

  test "reports DNS failures as transient" do
    assert {:error, %Error{reason: :dns_resolution_failed, data: %{transient: true}}} =
             SafeFetch.get("https://client.test/x", resolver: fn _ -> {:error, :nxdomain} end)

    assert {:error, %Error{reason: :dns_resolution_failed}} =
             SafeFetch.get("https://client.test/x", resolver: fn _ -> {:ok, []} end)
  end

  test "does not start a DNS lookup once the time budget is spent" do
    assert {:error, %Error{reason: :dns_resolution_failed, data: %{original_reason: :timeout, transient: true}}} =
             SafeFetch.get("https://client.test/x", timeout: 0)
  end

  test "rejects a body larger than max_bytes" do
    {server, opts} = start(fn _ -> json(String.duplicate("a", 6_000)) end)

    assert {:error, %Error{reason: :response_too_large, data: %{max_bytes: 5_120, transient: false}}} =
             SafeFetch.get(server.url <> "/client.json", opts)

    assert {:ok, %{body: body}} = SafeFetch.get(server.url <> "/client.json", Keyword.put(opts, :max_bytes, 10_000))
    assert byte_size(body) == 6_000
  end

  test "rejects an oversized chunked body without a content-length" do
    chunk = String.duplicate("a", 4_000)
    size = Integer.to_string(byte_size(chunk), 16)

    {server, opts} =
      start(fn _ ->
        {:raw,
         [
           "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: application/json\r\n\r\n",
           [size, "\r\n", chunk, "\r\n", size, "\r\n", chunk, "\r\n0\r\n\r\n"]
         ]}
      end)

    assert {:error, %Error{reason: :response_too_large}} = SafeFetch.get(server.url <> "/client.json", opts)
  end

  test "gives up after the overall timeout" do
    {server, opts} = start(fn _ -> :hang end)

    assert {:error, %Error{reason: :fetch_timeout, data: %{transient: true}}} =
             SafeFetch.get(server.url <> "/client.json", Keyword.put(opts, :timeout, 200))
  end
end
