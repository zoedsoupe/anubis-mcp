defmodule Anubis.Server.SamplingRequestTest do
  use ExUnit.Case, async: false

  alias Anubis.Server
  alias Anubis.Server.Context
  alias Anubis.Server.Frame
  alias Anubis.Server.Notifier

  @messages [%{"role" => "user", "content" => %{"type" => "text", "text" => "Hello"}}]

  test "send_sampling_request forwards tool options and omits nil tool options" do
    Server.put_session(self())

    assert :ok =
             Server.send_sampling_request(@messages,
               max_tokens: 20,
               tools: [],
               tool_choice: %{"mode" => "none"}
             )

    assert_receive {:send_sampling_request, params, 30_000}
    assert params["tools"] == []
    assert params["toolChoice"] == %{"mode" => "none"}

    assert :ok = Server.send_sampling_request(@messages, tools: nil, tool_choice: nil)
    assert_receive {:send_sampling_request, params, 30_000}
    refute Map.has_key?(params, "tools")
    refute Map.has_key?(params, "toolChoice")
  end

  test "notifier sampling_request forwards tool options and omits nils" do
    frame = %Frame{context: %Context{session_pid: self()}}

    assert :ok = Notifier.sampling_request(frame, @messages, tools: nil, tool_choice: nil)
    assert_receive {:send_sampling_request, params, 30_000}
    refute Map.has_key?(params, "tools")
    refute Map.has_key?(params, "toolChoice")
  end
end
