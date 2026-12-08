defmodule Anubis.AuthorizationServer.Cache do
  @moduledoc """
  Behaviour for caching resolved Client ID Metadata Documents.

  `Anubis.AuthorizationServer.ClientIdMetadataDocument.resolve/2` stores only
  documents that were fetched and validated successfully; error responses and
  invalid documents are never cached. Each entry has two times, in Unix seconds:

    * `expires_at` - until when the entry is fresh and served without a fetch;
    * `discard_at` - until when a stale entry may still be served if a re-fetch
      fails transiently (network error, timeout, `5xx`).

  `Anubis.AuthorizationServer.Cache.ETS` is a bounded, single-node
  implementation. Implement this behaviour to share entries between nodes.
  Configure a cache as `{module, cache}`, where `cache` is the term passed to
  each callback.

  `ttl/2` computes freshness from the response's HTTP cache headers.
  """

  alias Anubis.AuthorizationServer.Client

  @type cache :: term()
  @type entry :: %{client: Client.t(), expires_at: integer(), discard_at: integer()}

  @doc "Returns the entry for `client_id`, unless it is past `discard_at`."
  @callback get(cache(), client_id :: String.t()) :: {:ok, entry()} | :error

  @doc "Stores an entry for `client_id`. A cache may decline to store it, for example when full."
  @callback put(cache(), client_id :: String.t(), entry()) :: :ok

  @doc "Removes the entry for `client_id`."
  @callback delete(cache(), client_id :: String.t()) :: :ok

  @default_ttl 300
  @max_ttl 86_400

  @doc """
  Returns how many seconds a response may be cached, from its headers.

  Follows `Cache-Control` (RFC 9111): `no-store` and `no-cache` give `0`;
  otherwise `s-maxage`, then `max-age`, minus the `Age` header. `Expires` is
  ignored, as the draft allows. Without a freshness directive, `:default_ttl`
  applies (default `300`). The result never exceeds `:max_ttl` (default `86_400`),
  whatever the headers say.

  Header names must be lowercase.
  """
  @spec ttl([{String.t(), String.t()}], keyword()) :: non_neg_integer()
  def ttl(headers, opts \\ []) do
    directives = cache_control(headers)
    max_ttl = Keyword.get(opts, :max_ttl, @max_ttl)

    ttl =
      cond do
        Map.has_key?(directives, "no-store") or Map.has_key?(directives, "no-cache") -> 0
        seconds = delta(directives["s-maxage"]) || delta(directives["max-age"]) -> max(seconds - age(headers), 0)
        true -> Keyword.get(opts, :default_ttl, @default_ttl)
      end

    min(ttl, max_ttl)
  end

  defp cache_control(headers) do
    headers
    |> Enum.filter(fn {name, _} -> name == "cache-control" end)
    |> Enum.flat_map(fn {_, value} -> String.split(value, ",") end)
    |> Map.new(fn directive ->
      case directive |> String.trim() |> String.split("=", parts: 2) do
        [name, value] -> {String.downcase(name), value |> String.trim() |> String.trim("\"")}
        [name] -> {String.downcase(name), nil}
      end
    end)
  end

  defp age(headers) do
    case List.keyfind(headers, "age", 0) do
      {_, value} -> delta(value) || 0
      nil -> 0
    end
  end

  defp delta(nil), do: nil

  defp delta(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds
      _ -> nil
    end
  end
end
