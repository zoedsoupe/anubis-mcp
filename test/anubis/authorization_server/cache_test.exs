defmodule Anubis.AuthorizationServer.CacheTest do
  use ExUnit.Case, async: true

  alias Anubis.AuthorizationServer.Cache
  alias Anubis.AuthorizationServer.Client

  describe "ttl/2" do
    test "uses max-age, preferring s-maxage, minus Age" do
      assert Cache.ttl([{"cache-control", "public, max-age=600"}]) == 600
      assert Cache.ttl([{"cache-control", "max-age=600, s-maxage=120"}]) == 120
      assert Cache.ttl([{"cache-control", "max-age=600"}, {"age", "100"}]) == 500
      assert Cache.ttl([{"cache-control", "max-age=60"}, {"age", "100"}]) == 0
      assert Cache.ttl([{"cache-control", "Max-Age=\"30\""}]) == 30
    end

    test "does not cache no-store or no-cache responses" do
      assert Cache.ttl([{"cache-control", "no-store"}]) == 0
      assert Cache.ttl([{"cache-control", "max-age=600, no-cache"}]) == 0
    end

    test "applies the default TTL without a freshness directive, ignoring Expires" do
      assert Cache.ttl([]) == 300
      assert Cache.ttl([{"expires", "Thu, 01 Jan 2099 00:00:00 GMT"}]) == 300
      assert Cache.ttl([{"cache-control", "public"}], default_ttl: 42) == 42
      assert Cache.ttl([{"cache-control", "max-age=bogus"}]) == 300
    end

    test "caps the TTL at max_ttl" do
      assert Cache.ttl([{"cache-control", "max-age=31536000"}]) == 86_400
      assert Cache.ttl([{"cache-control", "max-age=600"}], max_ttl: 60) == 60
      assert Cache.ttl([], default_ttl: 600, max_ttl: 60) == 60
    end
  end

  describe "ETS" do
    setup do
      name = :"cache_#{System.unique_integer([:positive])}"
      start_supervised!({Cache.ETS, name: name, max_entries: 2})
      {:ok, {:ok, client} = Client.new(%{client_id: "c", redirect_uris: ["https://a.example/cb"]}, :pre_registered)}
      %{table: name, client: client}
    end

    defp entry(client, expires_in, discard_in) do
      now = System.system_time(:second)
      %{client: client, expires_at: now + expires_in, discard_at: now + discard_in}
    end

    test "stores, returns and deletes entries", %{table: table, client: client} do
      assert :error = Cache.ETS.get(table, "a")
      :ok = Cache.ETS.put(table, "a", entry(client, 60, 120))
      assert {:ok, %{client: ^client}} = Cache.ETS.get(table, "a")
      :ok = Cache.ETS.delete(table, "a")
      assert :error = Cache.ETS.get(table, "a")
    end

    test "hides entries past discard_at", %{table: table, client: client} do
      :ok = Cache.ETS.put(table, "a", entry(client, -10, -1))
      assert :error = Cache.ETS.get(table, "a")
    end

    test "is bounded, sweeping discarded entries first", %{table: table, client: client} do
      :ok = Cache.ETS.put(table, "a", entry(client, 60, 120))
      :ok = Cache.ETS.put(table, "b", entry(client, -10, -1))
      :ok = Cache.ETS.put(table, "c", entry(client, 60, 120))
      assert {:ok, _} = Cache.ETS.get(table, "c")

      :ok = Cache.ETS.put(table, "d", entry(client, 60, 120))
      assert :error = Cache.ETS.get(table, "d")

      # Updating an existing key is always allowed.
      :ok = Cache.ETS.put(table, "a", entry(client, 90, 180))
      assert {:ok, %{expires_at: expires_at}} = Cache.ETS.get(table, "a")
      assert expires_at > System.system_time(:second) + 60
    end

    test "stays bounded under concurrent writers", %{table: table, client: client} do
      1..50
      |> Task.async_stream(&Cache.ETS.put(table, "client-#{&1}", entry(client, 60, 120)), max_concurrency: 50)
      |> Stream.run()

      assert :ets.info(table, :size) == 2
      assert_raise ArgumentError, fn -> :ets.insert(table, {"direct", entry(client, 60, 120)}) end
    end
  end
end
