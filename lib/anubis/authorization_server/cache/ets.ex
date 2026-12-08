defmodule Anubis.AuthorizationServer.Cache.ETS do
  @moduledoc """
  A bounded, single-node `Anubis.AuthorizationServer.Cache` backed by ETS.

  Client IDs come from untrusted requests, so the table is bounded: when it holds
  `:max_entries` entries, discarded entries are swept, and if it is still full the
  new entry is not cached. Entries past `discard_at` are also swept every
  `:sweep_interval` milliseconds.

  Add it to your supervision tree:

      children = [
        {Anubis.AuthorizationServer.Cache.ETS, name: MyApp.ClientMetadataCache}
      ]

  and pass `cache: {Anubis.AuthorizationServer.Cache.ETS, MyApp.ClientMetadataCache}`
  to `Anubis.AuthorizationServer.ClientIdMetadataDocument.resolve/2`.

  ## Options

    * `:name` - required; also the name of the ETS table.
    * `:max_entries` - default `10_000`.
    * `:sweep_interval` - default `60_000`.
  """

  @behaviour Anubis.AuthorizationServer.Cache

  use GenServer

  alias Anubis.AuthorizationServer.Cache

  @default_max_entries 10_000
  @default_sweep_interval 60_000
  # Client IDs are strings, so an atom key cannot collide with an entry.
  @settings_key :max_entries

  @doc false
  def child_spec(opts) do
    %{id: {__MODULE__, Keyword.fetch!(opts, :name)}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Starts the cache. See the module documentation for options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl Cache
  def get(table, client_id) do
    now = System.system_time(:second)

    case :ets.lookup(table, client_id) do
      [{^client_id, %{discard_at: discard_at} = entry}] when discard_at > now -> {:ok, entry}
      _ -> :error
    end
  end

  @impl Cache
  def put(table, client_id, entry) do
    [{_, max_entries}] = :ets.lookup(table, @settings_key)

    if :ets.member(table, client_id) or room?(table, max_entries) do
      :ets.insert(table, {client_id, entry})
    end

    :ok
  end

  @impl Cache
  def delete(table, client_id) do
    :ets.delete(table, client_id)
    :ok
  end

  @impl GenServer
  def init(opts) do
    table = :ets.new(Keyword.fetch!(opts, :name), [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(table, {@settings_key, Keyword.get(opts, :max_entries, @default_max_entries)})
    interval = Keyword.get(opts, :sweep_interval, @default_sweep_interval)
    schedule(interval)
    {:ok, %{table: table, interval: interval}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    sweep(state.table)
    schedule(state.interval)
    {:noreply, state}
  end

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)

  defp room?(table, max_entries) do
    if size(table) < max_entries do
      true
    else
      sweep(table)
      size(table) < max_entries
    end
  end

  # The settings row is not an entry.
  defp size(table), do: :ets.info(table, :size) - 1

  defp sweep(table) do
    now = System.system_time(:second)
    :ets.select_delete(table, [{{:_, %{discard_at: :"$1"}}, [{:"=<", :"$1", now}], [true]}])
  end
end
