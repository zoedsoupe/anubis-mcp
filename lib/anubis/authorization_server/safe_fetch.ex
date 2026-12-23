defmodule Anubis.AuthorizationServer.SafeFetch do
  @moduledoc """
  Fetches a URL supplied by an untrusted client, with server-side request forgery
  (SSRF) protections.

  An authorization server that accepts Client ID Metadata Documents fetches URLs
  chosen by whoever starts an authorization request. The draft requires that it
  never fetch the document, or a URL found in it, from a special-use address
  (RFC 6890), and never follow redirects. `get/2`:

    * accepts only absolute `https` URLs without user information;
    * resolves the host itself and refuses the request when **any** resolved
      address is special-use (see `Anubis.AuthorizationServer.SpecialUseAddress`);
    * connects to a vetted address, while TLS server name indication and
      certificate verification still use the URL's host, so a second DNS answer
      cannot redirect the connection (DNS rebinding);
    * sends no cookies or credentials, only `accept` and `user-agent` headers;
    * never follows redirects: a `3xx` response is returned like any other status;
    * stops reading after `:max_bytes` and after an overall `:timeout`.

  It speaks HTTP/1.1 over a fresh connection per request, without a pool.

  ## Options

    * `:max_bytes` - largest response body accepted (default `5_120`, the size the
      Client ID Metadata Document draft recommends).
    * `:timeout` - overall time budget in milliseconds for resolution, connection
      and response (default `5_000`).
    * `:accept` - the `accept` header (default `"application/json"`).
    * `:allow_loopback` - also allow loopback addresses (default `false`). The draft
      permits this only for development and testing; never enable it in production.
    * `:resolver` - `fn host -> {:ok, [:inet.ip_address()]} | {:error, reason} end`,
      replacing DNS resolution through `:inet`.
    * `:transport_opts` - extra `:ssl` options, for example `cacerts` in tests.

  Errors are `Anubis.MCP.Error` structs. `data.transient` is `true` for failures
  that may succeed on retry (DNS, connection and timeout errors), and `false` for
  refusals such as `:forbidden_address`.
  """

  alias Anubis.AuthorizationServer.SpecialUseAddress
  alias Anubis.MCP.Error
  alias Mint.HTTP1

  @type response :: %{status: pos_integer(), headers: [{String.t(), String.t()}], body: binary()}

  @default_max_bytes 5_120
  @default_timeout 5_000

  @doc """
  Performs a guarded `GET` request to `url`. See the module documentation.
  """
  @spec get(String.t(), keyword()) :: {:ok, response()} | {:error, Error.t()}
  def get(url, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, uri} <- parse(url),
         {:ok, addresses} <- resolve(uri.host, deadline, opts),
         :ok <- check_addresses(addresses, opts) do
      request(uri, addresses, deadline, opts)
    end
  end

  defp parse(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, port: port} = uri}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        {:ok, uri}

      _ ->
        error(:invalid_fetch_url, false)
    end
  end

  defp parse(_url), do: error(:invalid_fetch_url, false)

  defp resolve(host, deadline, opts) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} -> {:ok, [address]}
      {:error, _} -> resolve_name(host, deadline, opts)
    end
  end

  defp resolve_name(host, deadline, opts) do
    resolver = Keyword.get(opts, :resolver, &getaddrs(&1, deadline))

    case resolver.(host) do
      {:ok, [_ | _] = addresses} -> {:ok, Enum.uniq(addresses)}
      {:ok, []} -> error(:dns_resolution_failed, true, %{host: host})
      {:error, reason} -> error(:dns_resolution_failed, true, %{host: host, original_reason: reason})
    end
  end

  defp getaddrs(host, deadline) do
    name = String.to_charlist(host)

    case {lookup(name, :inet, deadline), lookup(name, :inet6, deadline)} do
      {{:error, reason}, {:error, _}} -> {:error, reason}
      {ipv4, ipv6} -> {:ok, addresses(ipv4) ++ addresses(ipv6)}
    end
  end

  # :inet.getaddrs/3 starts a timer of its own on every call, so each lookup gets
  # only what is left of the overall budget, and none runs once it is spent.
  defp lookup(name, family, deadline) do
    case remaining(deadline) do
      0 -> {:error, :timeout}
      timeout -> :inet.getaddrs(name, family, timeout)
    end
  end

  defp addresses({:ok, addresses}), do: addresses
  defp addresses({:error, _reason}), do: []

  # Refuse when any answer is special-use, not just the one we would connect to:
  # mixed answers are a sign of an attempt to reach an internal address.
  defp check_addresses(addresses, opts) do
    allow_loopback = Keyword.get(opts, :allow_loopback, false)

    case Enum.find(
           addresses,
           &(SpecialUseAddress.special_use?(&1) and not (allow_loopback and SpecialUseAddress.loopback?(&1)))
         ) do
      nil -> :ok
      address -> error(:forbidden_address, false, %{address: address |> :inet.ntoa() |> to_string()})
    end
  end

  defp request(uri, addresses, deadline, opts) do
    case connect(uri, addresses, deadline, opts) do
      {:ok, conn} ->
        try do
          send_request(conn, uri, deadline, opts)
        after
          HTTP1.close(conn)
        end

      {:error, reason} ->
        error(:fetch_failed, true, %{original_reason: reason})
    end
  end

  defp connect(_uri, [], _deadline, _opts), do: {:error, :no_address}

  defp connect(uri, [address | rest], deadline, opts) do
    transport_opts = Keyword.merge([timeout: remaining(deadline)], Keyword.get(opts, :transport_opts, []))

    # Mint.HTTP1 directly, not Mint.HTTP with `protocols: [:http1]`: same connection,
    # and Dialyzer on OTP 27 rejects the opaque connection passed to Mint.HTTP.
    case HTTP1.connect(:https, address, uri.port, hostname: uri.host, mode: :passive, transport_opts: transport_opts) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} when rest == [] -> {:error, reason}
      {:error, _reason} -> connect(uri, rest, deadline, opts)
    end
  end

  defp send_request(conn, uri, deadline, opts) do
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    headers = [
      {"accept", Keyword.get(opts, :accept, "application/json")},
      {"user-agent", "anubis-mcp"}
    ]

    case HTTP1.request(conn, "GET", path, headers, nil) do
      {:ok, conn, ref} ->
        receive_response(conn, ref, %{status: nil, headers: [], body: [], size: 0}, deadline, opts)

      {:error, _conn, reason} ->
        error(:fetch_failed, true, %{original_reason: reason})
    end
  end

  defp receive_response(conn, ref, acc, deadline, opts) do
    case remaining(deadline) do
      0 ->
        error(:fetch_timeout, true)

      timeout ->
        case HTTP1.recv(conn, 0, timeout) do
          {:ok, conn, responses} -> handle_responses(responses, conn, ref, acc, deadline, opts)
          {:error, _conn, %Mint.TransportError{reason: :timeout}, _} -> error(:fetch_timeout, true)
          {:error, _conn, reason, _responses} -> error(:fetch_failed, true, %{original_reason: reason})
        end
    end
  end

  defp handle_responses([], conn, ref, acc, deadline, opts), do: receive_response(conn, ref, acc, deadline, opts)

  defp handle_responses([response | rest], conn, ref, acc, deadline, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)

    case response do
      # A status starts a new response. Dropping the headers collected so far keeps
      # those of an informational (1xx) response out of the final one.
      {:status, ^ref, status} ->
        handle_responses(rest, conn, ref, %{acc | status: status, headers: []}, deadline, opts)

      {:headers, ^ref, headers} ->
        headers = acc.headers ++ Enum.map(headers, fn {name, value} -> {String.downcase(name), value} end)

        if content_length(headers) > max_bytes do
          error(:response_too_large, false, %{max_bytes: max_bytes})
        else
          handle_responses(rest, conn, ref, %{acc | headers: headers}, deadline, opts)
        end

      {:data, ^ref, data} ->
        size = acc.size + byte_size(data)

        if size > max_bytes do
          error(:response_too_large, false, %{max_bytes: max_bytes})
        else
          handle_responses(rest, conn, ref, %{acc | body: [acc.body, data], size: size}, deadline, opts)
        end

      {:done, ^ref} ->
        {:ok, %{status: acc.status, headers: acc.headers, body: IO.iodata_to_binary(acc.body)}}

      {:error, ^ref, reason} ->
        error(:fetch_failed, true, %{original_reason: reason})

      _other ->
        handle_responses(rest, conn, ref, acc, deadline, opts)
    end
  end

  defp content_length(headers) do
    with {_, value} <- List.keyfind(headers, "content-length", 0),
         {length, ""} <- Integer.parse(String.trim(value)) do
      length
    else
      _ -> 0
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp error(reason, transient, data \\ %{}) do
    {:error, Error.transport(reason, Map.put(data, :transient, transient))}
  end
end
