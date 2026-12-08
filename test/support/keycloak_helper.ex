defmodule KeycloakHelper do
  @moduledoc """
  Drives a local Keycloak for the `:keycloak` authorization tests.

  Start Keycloak with `test/support/keycloak/start.sh`. Each test module gets its
  own realm, created through the admin REST API and deleted afterwards, so the
  tests can be rerun against the same container.

  The realm is set up as the Keycloak MCP guide describes:

    * a confidential `mcp-server` client whose `resource_url` is the MCP URL
      (resource indicators, RFC 8707);
    * a client policy that applies the Client ID Metadata Document executor to
      `https` client IDs on `host.docker.internal`, with the MCP URL in its
      resource indicator allow list;
    * anonymous Dynamic Client Registration for loopback redirect URIs;
    * a default client scope that adds the `mcp-server` audience to clients
      registered later, which non-CIMD clients need to request the resource.
  """

  @finch Anubis.Finch
  @user "alice"
  @password "alice"

  @doc "`KEYCLOAK_URL`, or `localhost` on `KEYCLOAK_PORT` (default 8180), the port `start.sh` publishes."
  def base_url do
    System.get_env("KEYCLOAK_URL") || "http://localhost:#{System.get_env("KEYCLOAK_PORT", "8180")}"
  end

  def cert_dir, do: Mix.Project.build_path() |> Path.dirname() |> Path.join("keycloak")

  def available? do
    match?({:ok, %{status: 200}}, request(:get, base_url() <> "/realms/master"))
  end

  @doc "Creates `realm` configured for an MCP server at `mcp_url` and a document host."
  def setup_realm!(realm, mcp_url, document_host) do
    token = admin_token!()
    admin = base_url() <> "/admin/realms"

    post!(token, admin, %{realm: realm, enabled: true})

    post!(token, "#{admin}/#{realm}/users", %{
      username: @user,
      enabled: true,
      email: "#{@user}@example.com",
      emailVerified: true,
      firstName: "Alice",
      lastName: "Test",
      credentials: [%{type: "password", value: @password, temporary: false}]
    })

    post!(token, "#{admin}/#{realm}/clients", %{
      clientId: "mcp-server",
      enabled: true,
      publicClient: false,
      standardFlowEnabled: false,
      attributes: %{resource_url: mcp_url}
    })

    put!(token, "#{admin}/#{realm}/client-policies/profiles", %{
      profiles: [
        %{
          name: "cimd",
          executors: [
            %{
              executor: "client-id-metadata-document",
              configuration: %{
                "cimd-allow-http-scheme" => false,
                # host.docker.internal resolves to a private address.
                "cimd-allow-private-use-addresses" => true,
                "cimd-allow-permitted-domains" => [document_host, "127.0.0.1"],
                "cimd-restrict-same-domain" => false,
                "cimd-resource-indicator-allow-list" => [mcp_url],
                "only-allow-confidential-client" => false
              }
            }
          ]
        }
      ]
    })

    put!(token, "#{admin}/#{realm}/client-policies/policies", %{
      policies: [
        %{
          name: "cimd",
          enabled: true,
          conditions: [
            %{
              condition: "client-id-uri",
              configuration: %{
                "client-id-uri-scheme" => ["https"],
                "client-id-uri-allow-permitted-domains" => [document_host]
              }
            }
          ],
          profiles: ["cimd"]
        }
      ]
    })

    trusted_hosts =
      token
      |> get!(
        "#{admin}/#{realm}/components?type=org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy"
      )
      |> Enum.find(&(&1["subType"] == "anonymous" and &1["providerId"] == "trusted-hosts"))

    put!(token, "#{admin}/#{realm}/components/#{trusted_hosts["id"]}", %{
      trusted_hosts
      | "config" => %{
          "host-sending-registration-request-must-match" => ["false"],
          "client-uris-must-match" => ["true"],
          "trusted-hosts" => ["127.0.0.1"]
        }
    })

    post!(token, "#{admin}/#{realm}/client-scopes", %{
      name: "mcp-audience",
      protocol: "openid-connect",
      attributes: %{"include.in.token.scope" => "false", "display.on.consent.screen" => "false"},
      protocolMappers: [
        %{
          name: "mcp-audience",
          protocol: "openid-connect",
          protocolMapper: "oidc-audience-mapper",
          config: %{"included.client.audience" => "mcp-server", "access.token.claim" => "true"}
        }
      ]
    })

    scope = token |> get!("#{admin}/#{realm}/client-scopes") |> Enum.find(&(&1["name"] == "mcp-audience"))
    put!(token, "#{admin}/#{realm}/default-default-client-scopes/#{scope["id"]}", nil)
    :ok
  end

  def delete_realm(realm) do
    request(:delete, "#{base_url()}/admin/realms/#{realm}", [bearer(admin_token!())])
  end

  @doc """
  Runs the authorization code flow with S256 PKCE as `alice`, accepting consent.

  Returns the parameters Keycloak sent to `redirect_uri` and the token response.
  """
  def authorize(metadata, client_id, redirect_uri, resource) do
    verifier = random()
    state = random()

    query =
      URI.encode_query(%{
        response_type: "code",
        client_id: client_id,
        redirect_uri: redirect_uri,
        scope: "openid",
        state: state,
        code_challenge: :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false),
        code_challenge_method: "S256",
        resource: resource
      })

    with {:ok, %{status: 200, body: page} = login} <- request(:get, metadata.authorization_endpoint <> "?" <> query),
         true <- page =~ "kc-form-login" || {:error, {:no_login_form, page}},
         jar = cookies(login, %{}),
         {:ok, resp} <- post_form(form_action(page), %{username: @user, password: @password}, jar),
         {:ok, callback} <- follow(resp, cookies(resp, jar), redirect_uri, 5),
         params = URI.decode_query(URI.parse(callback).query || ""),
         {:ok, code} <- validate_callback(params, state, metadata),
         {:ok, token} <-
           post_form(metadata.token_endpoint, %{
             grant_type: "authorization_code",
             code: code,
             redirect_uri: redirect_uri,
             client_id: client_id,
             code_verifier: verifier,
             resource: resource
           }) do
      {:ok, %{callback: params, status: token.status, token: JSON.decode!(token.body)}}
    end
  end

  @doc """
  Validates the parameters sent to the redirect URI before any token request.

  MCP requires checking `iss` first: when present it must equal the issuer from the
  authorization server metadata exactly, and it must be present when the server
  advertises `authorization_response_iss_parameter_supported`. This applies to
  error responses too. Then `state` must match, and the response must carry a code.
  """
  def validate_callback(params, state, metadata) do
    with :ok <- validate_iss(params["iss"], metadata),
         :ok <- if(params["state"] == state, do: :ok, else: {:error, :state_mismatch}) do
      case params do
        %{"error" => error} -> {:error, {:authorization_error, error}}
        %{"code" => code} when is_binary(code) and code != "" -> {:ok, code}
        _ -> {:error, :missing_code}
      end
    end
  end

  defp validate_iss(nil, %{authorization_response_iss_parameter_supported: true}), do: {:error, :missing_iss}
  defp validate_iss(nil, _metadata), do: :ok
  defp validate_iss(iss, %{authorization_server: iss}), do: :ok
  defp validate_iss(_iss, _metadata), do: {:error, :issuer_mismatch}

  # Follows Keycloak's own redirects and accepts the consent screen until the
  # browser would land on the client's redirect URI.
  defp follow(_resp, _jar, _redirect_uri, 0), do: {:error, :too_many_redirects}

  defp follow(resp, jar, redirect_uri, hops) do
    location = resp.headers |> List.keyfind("location", 0, {nil, nil}) |> elem(1)

    cond do
      location && String.starts_with?(location, redirect_uri) ->
        {:ok, location}

      location ->
        {:ok, next} = request(:get, location, cookie_header(jar))
        follow(next, cookies(next, jar), redirect_uri, hops - 1)

      resp.status == 200 and resp.body =~ ~s(name="accept") ->
        {:ok, next} = post_form(form_action(resp.body), %{accept: "Yes"}, jar)
        follow(next, cookies(next, jar), redirect_uri, hops - 1)

      true ->
        {:error, {:unexpected_response, resp.status, String.slice(resp.body, 0, 500)}}
    end
  end

  defp form_action(html) do
    [_, action] = Regex.run(~r/<form[^>]*action="([^"]+)"/, html)
    base_url() |> URI.merge(String.replace(action, "&amp;", "&")) |> URI.to_string()
  end

  defp post_form(url, fields, jar \\ %{}) do
    headers = [{"content-type", "application/x-www-form-urlencoded"} | cookie_header(jar)]
    request(:post, url, headers, URI.encode_query(fields))
  end

  defp cookies(resp, jar) do
    for {"set-cookie", value} <- resp.headers, reduce: jar do
      acc ->
        [pair | _] = String.split(value, ";")
        [name, cookie] = String.split(pair, "=", parts: 2)
        Map.put(acc, name, cookie)
    end
  end

  defp cookie_header(jar) when map_size(jar) == 0, do: []
  defp cookie_header(jar), do: [{"cookie", Enum.map_join(jar, "; ", fn {k, v} -> "#{k}=#{v}" end)}]

  defp admin_token! do
    {:ok, %{status: 200, body: body}} =
      post_form(base_url() <> "/realms/master/protocol/openid-connect/token", %{
        client_id: "admin-cli",
        username: "admin",
        password: "admin",
        grant_type: "password"
      })

    JSON.decode!(body)["access_token"]
  end

  defp get!(token, url) do
    {:ok, %{status: 200, body: body}} = request(:get, url, [bearer(token)])
    JSON.decode!(body)
  end

  defp post!(token, url, body), do: send!(:post, token, url, body)
  defp put!(token, url, body), do: send!(:put, token, url, body)

  defp send!(method, token, url, body) do
    headers = [bearer(token), {"content-type", "application/json"}]
    {:ok, %{status: status} = resp} = request(method, url, headers, body && JSON.encode!(body))
    if status not in 200..299, do: raise("Keycloak #{method} #{url} returned #{status}: #{resp.body}")
    resp
  end

  defp bearer(token), do: {"authorization", "Bearer " <> token}

  def request(method, url, headers \\ [], body \\ nil) do
    method |> Finch.build(url, headers, body) |> Finch.request(@finch, receive_timeout: 15_000)
  end

  defp random, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
