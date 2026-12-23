defmodule Anubis.Test.TLSDocumentServer do
  @moduledoc """
  A minimal HTTPS/1.1 server for testing `Anubis.AuthorizationServer.SafeFetch`.

  It listens on `127.0.0.1` with a certificate for `client.test`, signed by a
  throwaway root returned as `cacerts`. Each request is answered by `handler`,
  `fn %{path: path, headers: headers, sni: sni} -> response end`, where a response
  is `{status, headers, body}`, `{:raw, iodata}` or `:hang`. Each request is also
  sent to the starting process as `{:tls_document_request, request}`.
  """

  @hostname "client.test"

  def hostname, do: @hostname

  def start(handler) do
    owner = self()
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(@hostname)}]}
    key = {:rsa, 2048, 65_537}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: [key: key], intermediates: [], peer: [key: key, extensions: [san]]},
        client_chain: %{root: [key: key], intermediates: [], peer: [key: key]}
      })

    {:ok, listen} =
      :ssl.listen(0,
        certs_keys: [%{cert: server[:cert], key: server[:key]}],
        ip: {127, 0, 0, 1},
        active: false,
        reuseaddr: true,
        mode: :binary
      )

    {:ok, {_, port}} = :ssl.sockname(listen)
    pid = spawn_link(fn -> accept(listen, handler, owner) end)
    :ok = :ssl.controlling_process(listen, pid)

    %{port: port, cacerts: client[:cacerts], url: "https://#{@hostname}:#{port}"}
  end

  defp accept(listen, handler, owner) do
    case :ssl.transport_accept(listen) do
      {:ok, socket} ->
        spawn(fn -> serve(socket, handler, owner) end)
        accept(listen, handler, owner)

      {:error, _} ->
        :ok
    end
  end

  defp serve(socket, handler, owner) do
    with {:ok, socket} <- :ssl.handshake(socket, 5_000),
         {:ok, data} <- read_head(socket, "") do
      [request_line | header_lines] = String.split(data, "\r\n", trim: true)
      [_method, path, _version] = String.split(request_line, " ")

      headers =
        Map.new(header_lines, fn line ->
          [name, value] = String.split(line, ":", parts: 2)
          {String.downcase(name), String.trim(value)}
        end)

      sni =
        case :ssl.connection_information(socket, [:sni_hostname]) do
          {:ok, [sni_hostname: sni]} -> to_string(sni)
          _ -> nil
        end

      request = %{path: path, headers: headers, sni: sni}
      send(owner, {:tls_document_request, request})
      respond(socket, handler.(request))
    end
  end

  defp read_head(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      with {:ok, data} <- :ssl.recv(socket, 0, 5_000), do: read_head(socket, acc <> data)
    end
  end

  defp respond(_socket, :hang), do: Process.sleep(:infinity)

  defp respond(socket, {:raw, data}) do
    :ssl.send(socket, data)
    :ssl.close(socket)
  end

  defp respond(socket, {status, headers, body}) do
    headers = [{"content-length", Integer.to_string(byte_size(body))}, {"connection", "close"} | headers]
    head = Enum.map_join(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)

    :ssl.send(socket, ["HTTP/1.1 #{status} Status\r\n", head, "\r\n", body])
    :ssl.close(socket)
  end
end
