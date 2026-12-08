defmodule Anubis.AuthorizationServer.ClientIdMetadataDocumentTest do
  use ExUnit.Case, async: true

  alias Anubis.AuthorizationServer.Cache
  alias Anubis.AuthorizationServer.Client
  alias Anubis.AuthorizationServer.ClientIdMetadataDocument, as: CIMD
  alias Anubis.MCP.Error
  alias Anubis.Test.TLSDocumentServer

  @url "https://app.example.com/oauth/client.json"
  @issuer "https://auth.example.com"

  defp document(overrides \\ %{}) do
    Map.merge(
      %{
        "client_id" => @url,
        "client_name" => "Example MCP Client",
        "redirect_uris" => ["http://127.0.0.1:3000/callback", "http://localhost:3000/callback"],
        "grant_types" => ["authorization_code"],
        "response_types" => ["code"],
        "token_endpoint_auth_methods_supported" => ["none"]
      },
      overrides
    )
  end

  defp response(body, headers \\ [{"content-type", "application/json"}], status \\ 200) do
    %{status: status, headers: headers, body: body}
  end

  # A fetch stub that answers from a queue and reports each call to the test.
  defp stub(responses) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> responses end)

    fn url, _opts ->
      send(test, {:fetched, url})
      agent |> Agent.get_and_update(fn [next | rest] -> {next, rest} end) |> stub_result()
    end
  end

  # A bare map is a document to serve; anything else is returned as is.
  defp stub_result({_, _} = result), do: result
  defp stub_result(document), do: {:ok, response(JSON.encode!(document))}

  defp start_cache do
    name = :"cimd_cache_#{System.unique_integer([:positive])}"
    start_supervised!({Cache.ETS, name: name})
    {Cache.ETS, name}
  end

  describe "validate/3" do
    test "accepts the MCP example document" do
      assert {:ok, %Client{} = client} = CIMD.validate(document(), @url)
      assert client.client_id == @url
      assert client.source == :client_id_metadata_document
      assert client.client_name == "Example MCP Client"
      assert client.token_endpoint_auth_method == "none"
      assert client.trust == :unverified
      assert client.localhost_only?
      assert client.metadata["client_name"] == "Example MCP Client"
    end

    test "requires client_id to equal the URL exactly, without normalization" do
      for client_id <- [
            "https://app.example.com:443/oauth/client.json",
            "https://APP.example.com/oauth/client.json",
            "https://app.example.com/oauth/client.json/",
            "https://app.example.com/oauth/%63lient.json",
            nil
          ] do
        assert {:error, %Error{reason: :client_id_mismatch, data: %{oauth_error: "invalid_client"}}} =
                 CIMD.validate(document(%{"client_id" => client_id}), @url)
      end
    end

    test "requires client_name and redirect_uris" do
      for field <- ["client_name", "redirect_uris"] do
        assert {:error, %Error{reason: :invalid_client_metadata, data: %{field: ^field}}} =
                 CIMD.validate(Map.delete(document(), field), @url)
      end

      assert {:error, %Error{data: %{field: "redirect_uris"}}} =
               CIMD.validate(document(%{"redirect_uris" => []}), @url)
    end

    test "requires redirect URIs to be https or loopback http" do
      for uri <- [
            "http://app.example.com/cb",
            "com.example.app:/cb",
            "javascript:alert(1)",
            "https://app.example.com/cb#x"
          ] do
        assert {:error, %Error{data: %{field: "redirect_uris"}}} =
                 CIMD.validate(document(%{"redirect_uris" => [uri]}), @url)
      end

      assert {:ok, %Client{localhost_only?: false}} =
               CIMD.validate(document(%{"redirect_uris" => ["https://app.example.com/cb"]}), @url)
    end

    test "rejects shared secrets" do
      for overrides <- [
            %{"client_secret" => "s3cret"},
            %{"client_secret_expires_at" => 0},
            %{"token_endpoint_auth_methods_supported" => ["client_secret_basic"]},
            %{"token_endpoint_auth_methods_supported" => ["client_secret_post"]},
            %{"token_endpoint_auth_method" => "client_secret_basic"},
            %{"token_endpoint_auth_methods_supported" => ["none", "client_secret_jwt"]}
          ] do
        assert {:error, %Error{reason: :invalid_client_metadata, data: %{oauth_error: "invalid_client"}}} =
                 CIMD.validate(document(overrides), @url)
      end
    end

    test "rejects private keys in jwks, and jwks together with jwks_uri" do
      private = %{"keys" => [%{"kty" => "EC", "crv" => "P-256", "x" => "x", "y" => "y", "d" => "d"}]}

      assert {:error, %Error{data: %{field: "jwks"}}} = CIMD.validate(document(%{"jwks" => private}), @url)

      assert {:error, %Error{data: %{field: "jwks"}}} =
               CIMD.validate(document(%{"jwks" => %{"keys" => []}, "jwks_uri" => "https://app.example.com/jwks"}), @url)
    end

    test "defaults the token endpoint auth method to none, not client_secret_basic" do
      doc = Map.delete(document(), "token_endpoint_auth_methods_supported")
      assert {:ok, %Client{token_endpoint_auth_method: "none"}} = CIMD.validate(doc, @url)
    end

    test "reads the singular token_endpoint_auth_method only without the plural" do
      doc = document(%{"token_endpoint_auth_method" => "private_key_jwt", "jwks_uri" => "https://app.example.com/jwks"})

      assert {:error, %Error{reason: :invalid_client_metadata, data: %{field: "token_endpoint_auth_method"}}} =
               CIMD.validate(doc, @url)

      doc = Map.delete(doc, "token_endpoint_auth_methods_supported")
      assert {:ok, %Client{token_endpoint_auth_method: "private_key_jwt"}} = CIMD.validate(doc, @url)
    end

    test "selects the client's first supported method from token_endpoint_auth_methods_supported" do
      doc =
        document(%{
          "token_endpoint_auth_methods_supported" => ["tls_client_auth", "private_key_jwt", "none"],
          "jwks_uri" => "https://app.example.com/jwks.json"
        })

      assert {:ok, %Client{token_endpoint_auth_method: "private_key_jwt"}} = CIMD.validate(doc, @url)

      assert {:ok, %Client{token_endpoint_auth_method: "none"}} =
               CIMD.validate(doc, @url, token_endpoint_auth_methods_supported: ["none"])

      assert {:error, %Error{reason: :unsupported_token_endpoint_auth_method}} =
               CIMD.validate(doc, @url, token_endpoint_auth_methods_supported: ["client_secret_basic"])
    end

    test "requires jwks or jwks_uri for private_key_jwt" do
      assert {:error, %Error{reason: :invalid_client_metadata, data: %{field: "jwks"}}} =
               CIMD.validate(document(%{"token_endpoint_auth_methods_supported" => ["private_key_jwt"]}), @url)
    end

    test "filters grant and response types to what the server supports" do
      doc = document(%{"grant_types" => ["authorization_code", "refresh_token", "urn:example:custom"]})

      assert {:ok, %Client{grant_types: ["authorization_code", "refresh_token"]}} = CIMD.validate(doc, @url)

      assert {:error, %Error{reason: :unsupported_grant_types, data: %{oauth_error: "invalid_client"}}} =
               CIMD.validate(document(%{"grant_types" => ["client_credentials"]}), @url)

      assert {:error, %Error{reason: :unsupported_response_types}} =
               CIMD.validate(document(%{"response_types" => ["token"]}), @url)

      assert {:ok, %Client{grant_types: ["authorization_code"], response_types: ["code"]}} =
               CIMD.validate(Map.drop(document(), ["grant_types", "response_types"]), @url)
    end

    test "rejects non-map documents" do
      assert {:error, %Error{reason: :invalid_client_metadata}} = CIMD.validate(["not", "a", "map"], @url)
    end

    test "rejects documents with keys that are not strings" do
      # Otherwise the atom-keyed method would be validated, but "none" selected.
      mixed =
        document()
        |> Map.delete("token_endpoint_auth_methods_supported")
        |> Map.merge(%{
          token_endpoint_auth_methods_supported: ["private_key_jwt"],
          jwks_uri: "https://app.example.com/jwks"
        })

      assert {:error, %Error{reason: :invalid_client_metadata, data: %{field: "document", oauth_error: "invalid_client"}}} =
               CIMD.validate(mixed, @url)
    end
  end

  describe "resolve/2" do
    test "fetches and validates the document" do
      assert {:ok, %Client{client_id: @url}} = CIMD.resolve(@url, fetch: stub([document()]), issuer: @issuer)
      assert_received {:fetched, @url}
    end

    test "rejects invalid client identifier URLs before fetching" do
      fetch = fn _, _ -> flunk("must not fetch") end

      for client_id <- [
            "http://app.example.com/client.json",
            "https://app.example.com/a/../client.json",
            "https://user@app.example.com/client.json",
            "https://app.example.com/client.json#frag",
            "https://app.example.com",
            "https://app.example.com/",
            @issuer,
            "https://mcp.example.com/mcp"
          ] do
        assert {:error, %Error{reason: :invalid_client_id, data: %{oauth_error: "invalid_client"}}} =
                 CIMD.resolve(client_id,
                   fetch: fetch,
                   issuer: @issuer,
                   server_identifiers: ["https://mcp.example.com/mcp"]
                 )
      end
    end

    test "requires a 200 JSON response" do
      cases = [
        {response("{}", [{"content-type", "application/json"}], 404), :client_metadata_http_error},
        {response("{}", [{"content-type", "application/json"}], 301), :client_metadata_http_error},
        {response(JSON.encode!(document()), [{"content-type", "text/html"}]), :invalid_client_metadata},
        {response(JSON.encode!(document()), []), :invalid_client_metadata},
        {response("not json"), :invalid_client_metadata},
        {response("[]"), :invalid_client_metadata}
      ]

      for {response, reason} <- cases do
        assert {:error, %Error{reason: ^reason, data: %{transient: false}}} =
                 CIMD.resolve(@url, fetch: fn _, _ -> {:ok, response} end)
      end

      assert {:ok, _} =
               CIMD.resolve(@url,
                 fetch: fn _, _ ->
                   {:ok, response(JSON.encode!(document()), [{"content-type", "application/client+json; charset=utf-8"}])}
                 end
               )
    end

    test "marks 5xx, 408 and 429 responses as transient" do
      for status <- [500, 503, 408, 429] do
        assert {:error, %Error{reason: :client_metadata_http_error, data: %{status: ^status, transient: true}}} =
                 CIMD.resolve(@url, fetch: fn _, _ -> {:ok, response("", [], status)} end)
      end
    end

    test "applies the trust policy before fetching" do
      policy = fn
        "https://app.example.com/" <> _ -> :trusted
        "https://evil.example/" <> _ -> {:reject, :blocked_domain}
        _ -> :unverified
      end

      assert {:ok, %Client{trust: :trusted}} = CIMD.resolve(@url, fetch: stub([document()]), trust_policy: policy)

      evil = "https://evil.example/client.json"

      assert {:error, %Error{reason: :untrusted_client, data: %{original_reason: :blocked_domain}}} =
               CIMD.resolve(evil, fetch: fn _, _ -> flunk("must not fetch") end, trust_policy: policy)

      other = "https://other.example/client.json"

      assert {:ok, %Client{trust: :unverified}} =
               CIMD.resolve(other, fetch: stub([document(%{"client_id" => other})]), trust_policy: policy)
    end

    test "caches valid documents according to Cache-Control" do
      cache = start_cache()

      fetch =
        stub([
          {:ok,
           response(JSON.encode!(document()), [{"content-type", "application/json"}, {"cache-control", "max-age=600"}])}
        ])

      assert {:ok, _} = CIMD.resolve(@url, fetch: fetch, cache: cache)
      assert {:ok, _} = CIMD.resolve(@url, fetch: fetch, cache: cache)
      assert_received {:fetched, @url}
      refute_received {:fetched, @url}

      {Cache.ETS, table} = cache
      assert {:ok, %{expires_at: expires_at}} = Cache.ETS.get(table, @url)
      assert_in_delta expires_at, System.system_time(:second) + 600, 2
    end

    test "re-applies the trust policy to cached clients" do
      cache = start_cache()
      assert {:ok, %Client{trust: :unverified}} = CIMD.resolve(@url, fetch: stub([document()]), cache: cache)

      assert {:ok, %Client{trust: :trusted}} =
               CIMD.resolve(@url, fetch: fn _, _ -> flunk("cached") end, cache: cache, trust_policy: fn _ -> :trusted end)
    end

    test "does not cache no-store responses, errors or invalid documents" do
      cache = start_cache()

      no_store =
        {:ok, response(JSON.encode!(document()), [{"content-type", "application/json"}, {"cache-control", "no-store"}])}

      fetch =
        stub([
          no_store,
          {:ok, response("", [], 500)},
          document(%{"client_id" => "https://wrong.example/client.json"}),
          document()
        ])

      assert {:ok, _} = CIMD.resolve(@url, fetch: fetch, cache: cache)
      assert {:error, %Error{reason: :client_metadata_http_error}} = CIMD.resolve(@url, fetch: fetch, cache: cache)
      assert {:error, %Error{reason: :client_id_mismatch}} = CIMD.resolve(@url, fetch: fetch, cache: cache)
      assert {:ok, _} = CIMD.resolve(@url, fetch: fetch, cache: cache)

      for _ <- 1..4, do: assert_received({:fetched, @url})
    end

    test "validates cached documents again under the options of each call" do
      cache = start_cache()

      doc =
        document(%{
          "token_endpoint_auth_methods_supported" => ["none", "private_key_jwt"],
          "jwks_uri" => "https://app.example.com/jwks",
          "grant_types" => ["authorization_code", "refresh_token"]
        })

      cached = fn _, _ -> flunk("cached") end

      assert {:ok, %Client{token_endpoint_auth_method: "none", grant_types: ["authorization_code", "refresh_token"]}} =
               CIMD.resolve(@url, fetch: stub([doc]), cache: cache)

      assert {:ok, %Client{token_endpoint_auth_method: "private_key_jwt", grant_types: ["authorization_code"]}} =
               CIMD.resolve(@url,
                 fetch: cached,
                 cache: cache,
                 token_endpoint_auth_methods_supported: ["private_key_jwt"],
                 grant_types_supported: ["authorization_code"]
               )

      # A policy that rejects the document does not evict it for the others.
      assert {:error, %Error{reason: :unsupported_token_endpoint_auth_method}} =
               CIMD.resolve(@url, fetch: cached, cache: cache, token_endpoint_auth_methods_supported: ["tls_client_auth"])

      assert {:ok, %Client{token_endpoint_auth_method: "none"}} = CIMD.resolve(@url, fetch: cached, cache: cache)
    end

    test "validates a stale client again before serving it on a transient failure" do
      cache = {Cache.ETS, table} = start_cache()
      {:ok, client} = CIMD.validate(document(), @url)
      now = System.system_time(:second)
      Cache.ETS.put(table, @url, %{client: client, expires_at: now - 1, discard_at: now + 60})
      transient = fn _, _ -> {:ok, response("", [], 503)} end

      assert {:error, %Error{reason: :client_metadata_http_error, data: %{transient: true}}} =
               CIMD.resolve(@url,
                 fetch: transient,
                 cache: cache,
                 token_endpoint_auth_methods_supported: ["private_key_jwt"]
               )

      assert {:ok, %Client{}} = CIMD.resolve(@url, fetch: transient, cache: cache)
    end

    test "drops the previous entry when a refreshed document must not be cached" do
      cache = {Cache.ETS, table} = start_cache()
      {:ok, old} = CIMD.validate(document(%{"redirect_uris" => ["https://app.example.com/old"]}), @url)
      now = System.system_time(:second)
      Cache.ETS.put(table, @url, %{client: old, expires_at: now - 1, discard_at: now + 60})

      refreshed = document(%{"redirect_uris" => ["https://app.example.com/new"]})
      headers = [{"content-type", "application/json"}, {"cache-control", "no-store"}]
      fetch = stub([{:ok, response(JSON.encode!(refreshed), headers)}, {:ok, response("", [], 503)}])

      assert {:ok, %Client{redirect_uris: ["https://app.example.com/new"]}} =
               CIMD.resolve(@url, fetch: fetch, cache: cache)

      assert :error = Cache.ETS.get(table, @url)
      assert {:error, %Error{data: %{transient: true}}} = CIMD.resolve(@url, fetch: fetch, cache: cache)
    end

    test "does not serve a stale client past its discard time" do
      defmodule LaxCache do
        @moduledoc false
        # Returns its entry whatever its age, as if it had expired during the fetch.
        @behaviour Cache

        @impl true
        def get(entry, _client_id), do: {:ok, entry}
        @impl true
        def put(_entry, _client_id, _new), do: :ok
        @impl true
        def delete(_entry, _client_id), do: :ok
      end

      {:ok, client} = CIMD.validate(document(), @url)
      now = System.system_time(:second)
      transient = fn _, _ -> {:ok, response("", [], 503)} end

      discarded = %{client: client, expires_at: now - 10, discard_at: now - 1}

      assert {:error, %Error{reason: :client_metadata_http_error, data: %{transient: true}}} =
               CIMD.resolve(@url, fetch: transient, cache: {LaxCache, discarded})

      assert {:ok, %Client{}} =
               CIMD.resolve(@url, fetch: transient, cache: {LaxCache, %{discarded | discard_at: now + 60}})
    end

    test "applies each call's max_stale to an entry stored under a longer one" do
      cache = {Cache.ETS, table} = start_cache()
      {:ok, client} = CIMD.validate(document(), @url)
      now = System.system_time(:second)
      Cache.ETS.put(table, @url, %{client: client, expires_at: now - 10, discard_at: now + 3_600})
      transient = fn _, _ -> {:ok, response("", [], 503)} end

      for max_stale <- [0, 5] do
        assert {:error, %Error{reason: :client_metadata_http_error, data: %{transient: true}}} =
                 CIMD.resolve(@url, fetch: transient, cache: cache, max_stale: max_stale)
      end

      assert {:ok, %Client{}} = CIMD.resolve(@url, fetch: transient, cache: cache, max_stale: 60)
    end

    test "serves a stale client on transient failures, and drops it on terminal ones" do
      cache = {Cache.ETS, table} = start_cache()
      {:ok, client} = CIMD.validate(document(), @url)
      now = System.system_time(:second)
      Cache.ETS.put(table, @url, %{client: client, expires_at: now - 1, discard_at: now + 60})

      transient = fn _, _ -> {:ok, response("", [], 503)} end
      assert {:ok, %Client{client_id: @url}} = CIMD.resolve(@url, fetch: transient, cache: cache)
      assert {:ok, _} = Cache.ETS.get(table, @url)

      terminal = fn _, _ -> {:ok, response("", [], 404)} end

      assert {:error, %Error{reason: :client_metadata_http_error, data: %{status: 404}}} =
               CIMD.resolve(@url, fetch: terminal, cache: cache)

      assert :error = Cache.ETS.get(table, @url)
      assert {:error, %Error{data: %{transient: true}}} = CIMD.resolve(@url, fetch: transient, cache: cache)
    end

    test "fetches over the network with SafeFetch" do
      server =
        TLSDocumentServer.start(fn %{path: path, headers: %{"host" => host}} ->
          client_id = if path == "/moved.json", do: "https://#{host}/elsewhere.json", else: "https://#{host}#{path}"
          {200, [{"content-type", "application/json"}], JSON.encode!(document(%{"client_id" => client_id}))}
        end)

      opts = [
        allow_loopback: true,
        resolver: fn "client.test" -> {:ok, [{127, 0, 0, 1}]} end,
        transport_opts: [cacerts: server.cacerts]
      ]

      url = server.url <> "/oauth/client.json"
      assert {:ok, %Client{client_id: ^url}} = CIMD.resolve(url, opts)
      assert {:error, %Error{reason: :client_id_mismatch}} = CIMD.resolve(server.url <> "/moved.json", opts)

      assert {:error, %Error{reason: :forbidden_address, data: %{oauth_error: "invalid_client"}}} =
               CIMD.resolve(url, Keyword.delete(opts, :allow_loopback))
    end
  end

  test "url?/1" do
    assert CIMD.url?(@url)
    refute CIMD.url?("abc123")
    refute CIMD.url?("http://app.example.com/client.json")
    refute CIMD.url?(nil)
  end
end
