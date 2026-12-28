defmodule StubClient do
  @moduledoc false
  use GenServer

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %{messages: [], subscriber: nil, connects: 0}, name: __MODULE__)
  end

  def init(state) do
    {:ok, state}
  end

  def get_messages do
    GenServer.call(__MODULE__, :get_messages)
  end

  @doc """
  How many `:connect` casts the stub has received (the transports cast it on start).
  """
  def connect_count do
    GenServer.call(__MODULE__, :connect_count)
  end

  def clear_messages do
    GenServer.call(__MODULE__, :clear_messages)
  end

  @doc """
  Subscribes the given pid to `{:stub_client_response, data}` messages emitted
  whenever the stub receives a response. Auto-clears on `clear_messages/0`.
  """
  def subscribe(pid \\ self()) do
    GenServer.call(__MODULE__, {:subscribe, pid})
  end

  def handle_call(:get_messages, _from, %{messages: messages} = state) do
    {:reply, Enum.reverse(messages), state}
  end

  def handle_call(:connect_count, _from, state) do
    {:reply, state.connects, state}
  end

  def handle_call(:clear_messages, _from, state) do
    {:reply, :ok, %{state | messages: [], subscriber: nil}}
  end

  def handle_call({:subscribe, pid}, _from, state) do
    {:reply, :ok, %{state | subscriber: pid}}
  end

  def handle_cast(msg, state), do: handle_info(msg, state)

  def handle_info(:connect, state), do: {:noreply, %{state | connects: state.connects + 1}}

  def handle_info(:initialize, state), do: {:noreply, state}

  def handle_info(:session_expired, state), do: {:noreply, state}

  def handle_info({:send_failed, request_id, reason}, %{subscriber: sub} = state) do
    if sub, do: send(sub, {:stub_client_send_failed, request_id, reason})
    {:noreply, state}
  end

  def handle_info({:response, data}, %{messages: messages, subscriber: sub} = state) do
    if sub, do: send(sub, {:stub_client_response, data})
    {:noreply, %{state | messages: [data | messages]}}
  end
end
