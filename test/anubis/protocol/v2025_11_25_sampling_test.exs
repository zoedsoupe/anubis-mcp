# credo:disable-for-this-file Credo.Check.Readability.ModuleNames
defmodule Anubis.Protocol.V2025_11_25SamplingTest do
  use ExUnit.Case, async: true

  alias Anubis.Protocol.V2025_03_26
  alias Anubis.Protocol.V2025_06_18
  alias Anubis.Protocol.V2025_11_25
  alias Anubis.Protocol.V2026_07_28

  @tool %{
    "name" => "weather",
    "description" => "Read the weather",
    "inputSchema" => %{
      "type" => "object",
      "properties" => %{"city" => %{"type" => "string"}},
      "required" => ["city"]
    }
  }

  @tool_use %{
    "type" => "tool_use",
    "id" => "call-1",
    "name" => "weather",
    "input" => %{"city" => "São Paulo"}
  }

  @tool_result %{
    "type" => "tool_result",
    "toolUseId" => "call-1",
    "content" => [%{"type" => "text", "text" => "sunny"}]
  }

  defp text(text), do: %{"type" => "text", "text" => text}

  defp message(role, content), do: %{"role" => role, "content" => content}

  defp params(messages) do
    %{
      "messages" => messages,
      "maxTokens" => 100,
      "tools" => [@tool],
      "toolChoice" => %{"mode" => "auto"}
    }
  end

  test "tool-enabled sampling is exclusive to the 2025-11-25 dialect" do
    assert V2025_11_25.supports_feature?(:sampling_tools)
    refute V2025_03_26.supports_feature?(:sampling_tools)
    refute V2025_06_18.supports_feature?(:sampling_tools)
    refute V2026_07_28.supports_feature?(:sampling_tools)
  end

  test "accepts tools, toolChoice, and a complete tool conversation" do
    messages = [
      message("user", text("What is the weather?")),
      message("assistant", [@tool_use]),
      message("user", [@tool_result])
    ]

    assert {:ok, validated} =
             Peri.validate(V2025_11_25.request_params_schema("sampling/createMessage"), params(messages))

    assert validated["tools"] == [@tool]
    assert validated["toolChoice"] == %{"mode" => "auto"}
  end

  test "rejects malformed tool declarations and choices" do
    messages = [message("user", text("weather?"))]

    assert {:error, _} =
             Peri.validate(
               V2025_11_25.request_params_schema("sampling/createMessage"),
               messages |> params() |> put_in(["tools", Access.at(0)], Map.delete(@tool, "inputSchema"))
             )

    assert {:error, _} =
             Peri.validate(
               V2025_11_25.request_params_schema("sampling/createMessage"),
               put_in(params(messages), ["toolChoice", "mode"], "sometimes")
             )
  end

  test "enforces tool content roles and matching adjacent tool results" do
    schema = V2025_11_25.request_params_schema("sampling/createMessage")

    for messages <- [
          [message("user", @tool_use)],
          [message("assistant", @tool_result)],
          [message("assistant", @tool_use), message("user", text("not a tool result"))],
          [
            message("assistant", @tool_use),
            message("user", %{@tool_result | "toolUseId" => "another-call"})
          ],
          [message("user", [@tool_result, text("mixed content")])]
        ] do
      assert {:error, _} = Peri.validate(schema, params(messages))
    end
  end

  test "sampling results accept tool use only in the new dialect" do
    result = %{
      "role" => "assistant",
      "content" => @tool_use,
      "model" => "test-model",
      "stopReason" => "toolUse"
    }

    assert {:ok, ^result} =
             Peri.validate(V2025_11_25.request_result_schema("sampling/createMessage"), result)

    assert {:ok, _} =
             Peri.validate(V2025_11_25.request_result_schema("sampling/createMessage"), %{
               result
               | "content" => [@tool_use]
             })

    for module <- [V2025_03_26, V2025_06_18] do
      assert {:error, _} = Peri.validate(module.request_result_schema("sampling/createMessage"), result)
    end
  end
end
