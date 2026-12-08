defmodule Anubis.AuthorizationServer.Cache.ETS do
  @moduledoc """
  A bounded, single-node `Anubis.AuthorizationServer.Cache` backed by ETS.

  Client IDs come from untrusted requests, so the table is bounded: when it holds
  `:max_entries` entries, discarded entries are swept, and if it is still full the
  new entry is not cached. Entries past `discard_at` are also swept every
  `:sweep_interval` milliseconds. Reads go straight to the table; writes go
  through the cache process, so concurrent writers cannot exceed the bound.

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
  def put(table, client_id, entry), do: GenServer.call(table, {:put, client_id, entry})

  @impl Cache
  def delete(table, client_id), do: GenServer.call(table, {:delete, client_id})

  @impl GenServer
  def init(opts) do
    table = :ets.new(Keyword.fetch!(opts, :name), [:named_table, :protected, :set, read_concurrency: true])
    interval = Keyword.get(opts, :sweep_interval, @default_sweep_interval)
    schedule(interval)
    {:ok, %{table: table, interval: interval, max_entries: Keyword.get(opts, :max_entries, @default_max_entries)}}
  end

  # Checking for room and inserting in one process keeps the two steps atomic.
  @impl GenServer
  def handle_call({:put, client_id, entry}, _from, state) do
    if :ets.member(state.table, client_id) or room?(state.table, state.max_entries) do
      :ets.insert(state.table, {client_id, entry})
    end

    {:reply, :ok, state}
  end

  def handle_call({:delete, client_id}, _from, state) do
    :ets.delete(state.table, client_id)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    sweep(state.table)
    schedule(state.interval)
    {:noreply, state}
  end

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)

  defp room?(table, max_entries) do
    if :ets.info(table, :size) < max_entries do
      true
    else
      sweep(table)
      :ets.info(table, :size) < max_entries
    end
  end

  defp sweep(table) do
    now = System.system_time(:second)
    :ets.select_delete(table, [{{:_, %{discard_at: :"$1"}}, [{:"=<", :"$1", now}], [true]}])
  end
end
