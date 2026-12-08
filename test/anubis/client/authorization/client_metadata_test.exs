defmodule Anubis.Client.Authorization.ClientMetadataTest do
  use ExUnit.Case, async: true

  alias Anubis.Client.Authorization.ClientMetadata

  @url "https://app.example.com/oauth/client.json"
  @fields %{client_name: "Example", redirect_uris: ["https://app.example.com/callback"]}

  describe "document/2" do
    test "builds a document whose client_id is the URL it is served from" do
      assert {:ok, document} = ClientMetadata.document(@url, @fields)

      assert document == %{
               "client_id" => @url,
               "client_name" => "Example",
               "redirect_uris" => ["https://app.example.com/callback"],
               "grant_types" => ["authorization_code"],
               "response_types" => ["code"],
               "token_endpoint_auth_methods_supported" => ["none"]
             }
    end

    test "derives token_endpoint_auth_methods_supported from a singular method" do
      fields =
        Map.merge(@fields, %{token_endpoint_auth_method: "private_key_jwt", jwks_uri: "https://app.example.com/jwks"})

      assert {:ok, %{"token_endpoint_auth_methods_supported" => ["private_key_jwt"]}} =
               ClientMetadata.document(@url, fields)

      fields = Map.put(@fields, :token_endpoint_auth_methods_supported, ["private_key_jwt", "none"])
      assert {:error, %{data: %{field: "jwks"}}} = ClientMetadata.document(@url, fields)
    end

    test "passes through other metadata and accepts string keys" do
      fields = %{"client_name" => "Example", "redirect_uris" => ["http://127.0.0.1/cb"], "logo_uri" => "https://x/l.png"}
      assert {:ok, %{"logo_uri" => "https://x/l.png"}} = ClientMetadata.document(@url, fields)
    end

    test "the URL wins over a client_id in the fields" do
      assert {:ok, %{"client_id" => @url}} = ClientMetadata.document(@url, Map.put(@fields, :client_id, "other"))
    end

    test "requires client_name and redirect_uris" do
      for {field, value} <- [client_name: nil, client_name: " ", redirect_uris: [], redirect_uris: ["no-scheme"]] do
        assert {:error, error} = ClientMetadata.document(@url, Map.put(@fields, field, value))
        assert error.reason == :invalid_client_metadata
        assert error.data.field == to_string(field)
      end
    end

    test "rejects redirect URIs with fragments" do
      fields = %{@fields | redirect_uris: ["https://app.example.com/callback#frag"]}
      assert {:error, %{data: %{field: "redirect_uris"}}} = ClientMetadata.document(@url, fields)
    end

    test "allows https and loopback http redirect URIs" do
      uris = [
        "https://app.example.com/callback",
        "http://127.0.0.1:3000/callback",
        "http://localhost/callback",
        "http://[::1]:8080/callback"
      ]

      assert {:ok, _} = ClientMetadata.document(@url, %{@fields | redirect_uris: uris})
    end

    test "rejects dangerous and non-loopback redirect URIs" do
      for uri <- [
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "vbscript:msgbox(1)",
            "myapp:/callback",
            "com.example.app:/callback",
            "http://app.example.com/callback",
            "http://10.0.0.1/callback",
            "https://user@app.example.com/callback",
            "https:///callback"
          ] do
        assert {:error, %{data: %{field: "redirect_uris"}}} =
                 ClientMetadata.document(@url, %{@fields | redirect_uris: [uri]}),
               uri

        assert {:error, %{data: %{field: "redirect_uris"}}} =
                 ClientMetadata.registration_request(%{@fields | redirect_uris: [uri]}),
               uri
      end
    end

    test "requires https for URL-valued metadata a server may display or fetch" do
      for field <- ["client_uri", "logo_uri", "policy_uri", "tos_uri", "jwks_uri"],
          value <- ["javascript:alert(1)", "http://app.example.com/x", "data:image/png;base64,AA", 42] do
        assert {:error, %{data: %{field: ^field}}} = ClientMetadata.document(@url, Map.put(@fields, field, value))
      end

      assert {:ok, _} = ClientMetadata.document(@url, Map.put(@fields, :logo_uri, "https://app.example.com/logo.png"))
    end

    test "rejects shared secrets" do
      assert {:error, %{data: %{field: "client_secret"}}} =
               ClientMetadata.document(@url, Map.put(@fields, :client_secret, "s3cret"))

      for method <- ["client_secret_basic", "client_secret_post", "client_secret_jwt"] do
        assert {:error, %{data: %{field: "token_endpoint_auth_method"}}} =
                 ClientMetadata.document(@url, Map.put(@fields, :token_endpoint_auth_method, method))

        assert {:error, %{data: %{field: "token_endpoint_auth_methods_supported"}}} =
                 ClientMetadata.document(@url, Map.put(@fields, :token_endpoint_auth_methods_supported, ["none", method]))
      end
    end

    test "allows private_key_jwt" do
      fields =
        Map.merge(@fields, %{token_endpoint_auth_method: "private_key_jwt", jwks_uri: "https://app.example.com/jwks"})

      assert {:ok, %{"token_endpoint_auth_method" => "private_key_jwt"}} = ClientMetadata.document(@url, fields)
    end

    test "accepts an inline JWK Set of public keys" do
      rsa = JOSE.JWK.generate_key({:rsa, 2048})
      ec = JOSE.JWK.generate_key({:ec, "P-256"})
      keys = for key <- [rsa, ec], do: key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map() |> elem(1)
      fields = Map.merge(@fields, %{token_endpoint_auth_method: "private_key_jwt", jwks: %{"keys" => keys}})

      assert {:ok, %{"jwks" => %{"keys" => ^keys}}} = ClientMetadata.document(@url, fields)
      assert {:ok, _} = ClientMetadata.document(@url, %{fields | jwks: %{keys: keys}})
    end

    test "rejects private, symmetric and malformed inline keys" do
      {_, private_rsa} = {:rsa, 2048} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_map()
      {_, private_ec} = {:ec, "P-256"} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_map()
      {_, symmetric} = {:oct, 32} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_map()
      {_, public} = {:ec, "P-256"} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      for jwks <- [
            %{"keys" => [private_rsa]},
            %{"keys" => [public, private_ec]},
            %{"keys" => [symmetric]},
            %{"keys" => [Map.delete(public, "kty")]},
            %{"keys" => []},
            %{"keys" => ["not a key"]},
            [public],
            "https://app.example.com/jwks"
          ] do
        fields = Map.merge(@fields, %{token_endpoint_auth_method: "private_key_jwt", jwks: jwks})
        assert {:error, %{data: %{field: "jwks"}}} = ClientMetadata.document(@url, fields), inspect(jwks)
        assert {:error, %{data: %{field: "jwks"}}} = ClientMetadata.registration_request(fields), inspect(jwks)
      end
    end

    test "rejects jwks together with jwks_uri" do
      {_, public} = {:ec, "P-256"} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      fields =
        Map.merge(@fields, %{
          token_endpoint_auth_method: "private_key_jwt",
          jwks: %{"keys" => [public]},
          jwks_uri: "https://app.example.com/jwks"
        })

      assert {:error, %{data: %{field: "jwks"}}} = ClientMetadata.document(@url, fields)
      assert {:error, %{data: %{field: "jwks"}}} = ClientMetadata.registration_request(fields)
    end
  end

  describe "validate_client_id/1" do
    test "accepts https URLs with a path, with or without a query" do
      assert :ok = ClientMetadata.validate_client_id(@url)
      assert :ok = ClientMetadata.validate_client_id("https://app.example.com:8443/client?v=1")
    end

    test "rejects URLs that cannot identify a client" do
      for url <- [
            "http://app.example.com/client.json",
            "https://app.example.com",
            "https://app.example.com/",
            "https://app.example.com/?v=1",
            "https://app.example.com/a/../client.json",
            "https://app.example.com/./client.json",
            "https://app.example.com/a/%2e%2e/client.json",
            "https://app.example.com/a/%2E/client.json",
            "https://app.example.com/client.json#frag",
            "https://user:pass@app.example.com/client.json",
            "/client.json",
            nil
          ] do
        assert {:error, %{data: %{field: "client_id"}}} = ClientMetadata.validate_client_id(url), inspect(url)
      end
    end
  end

  describe "validate_document/2" do
    test "requires client_id to equal the URL exactly" do
      {:ok, document} = ClientMetadata.document(@url, @fields)
      assert :ok = ClientMetadata.validate_document(document, @url)

      assert {:error, %{data: %{field: "client_id"}}} =
               ClientMetadata.validate_document(document, "https://APP.example.com/oauth/client.json")

      assert {:error, %{data: %{field: "client_id"}}} =
               ClientMetadata.validate_document(%{document | "client_id" => @url <> "?"}, @url)
    end

    test "applies RFC 7591 defaults to a static document without grant or response types" do
      document = %{
        "client_id" => @url,
        "client_name" => "Example",
        "redirect_uris" => ["https://app.example.com/callback"]
      }

      assert :ok = ClientMetadata.validate_document(document, @url)

      assert {:error, %{data: %{field: "grant_types"}}} =
               ClientMetadata.validate_document(Map.put(document, "grant_types", []), @url)
    end

    test "treats a document without an authentication method as none, not client_secret_basic" do
      document = %{"client_id" => @url, "client_name" => "Example", "redirect_uris" => ["https://app.example.com/cb"]}

      assert :ok = ClientMetadata.validate_document(document, @url)
      assert :ok = ClientMetadata.validate_document(Map.put(document, "token_endpoint_auth_method", "none"), @url)
    end

    test "checks token_endpoint_auth_methods_supported and its consistency with the singular" do
      document = %{"client_id" => @url, "client_name" => "Example", "redirect_uris" => ["https://app.example.com/cb"]}
      plural = Map.put(document, "token_endpoint_auth_methods_supported", ["none", "tls_client_auth"])

      assert :ok = ClientMetadata.validate_document(plural, @url)
      assert :ok = ClientMetadata.validate_document(Map.put(plural, "token_endpoint_auth_method", "none"), @url)

      assert {:error, %{data: %{field: "token_endpoint_auth_method"}}} =
               ClientMetadata.validate_document(Map.put(plural, "token_endpoint_auth_method", "private_key_jwt"), @url)

      for invalid <- [[], "none", [""], [1]] do
        assert {:error, %{data: %{field: "token_endpoint_auth_methods_supported"}}} =
                 ClientMetadata.validate_document(
                   Map.put(document, "token_endpoint_auth_methods_supported", invalid),
                   @url
                 )
      end

      assert {:error, %{data: %{field: "jwks"}}} =
               ClientMetadata.validate_document(Map.put(document, "token_endpoint_auth_method", "private_key_jwt"), @url)
    end

    test "rejects non-map documents" do
      assert {:error, %{data: %{field: "document"}}} = ClientMetadata.validate_document("{}", @url)
    end
  end

  describe "registration_request/1" do
    test "infers application_type native for loopback redirects" do
      fields = %{@fields | redirect_uris: ["http://127.0.0.1:3000/cb", "http://localhost/cb", "http://[::1]/cb"]}
      assert {:ok, request} = ClientMetadata.registration_request(fields)
      assert request["application_type"] == "native"
      refute Map.has_key?(request, "client_id")
    end

    test "infers application_type web for remote https redirects" do
      assert {:ok, %{"application_type" => "web"}} = ClientMetadata.registration_request(@fields)

      mixed = %{@fields | redirect_uris: ["http://localhost/cb", "https://app.example.com/cb"]}
      assert {:ok, %{"application_type" => "web"}} = ClientMetadata.registration_request(mixed)
    end

    test "keeps an explicit application_type and rejects unknown ones" do
      assert {:ok, %{"application_type" => "native"}} =
               ClientMetadata.registration_request(Map.put(@fields, :application_type, "native"))

      assert {:error, %{data: %{field: "application_type"}}} =
               ClientMetadata.registration_request(Map.put(@fields, :application_type, "desktop"))
    end

    test "does not accept a client_id" do
      assert {:error, %{data: %{field: "client_id"}}} =
               ClientMetadata.registration_request(Map.put(@fields, :client_id, @url))
    end
  end
end
