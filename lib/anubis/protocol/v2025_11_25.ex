# credo:disable-for-this-file Credo.Check.Readability.ModuleNames
defmodule Anubis.Protocol.V2025_11_25 do
  @moduledoc """
  Protocol implementation for MCP specification version 2025-11-25.

  Builds on 2025-06-18, adding:
  - Tasks — durable state machines for long-running requests:
    `tasks/get`, `tasks/result`, `tasks/list`, `tasks/cancel`, and the
    `notifications/tasks/status` notification.
  - Elicitation rework — titled and multi-select enums, schema defaults on
    every primitive, URL mode (`mode: "url"` with `url` and `elicitationId`),
    and the `notifications/elicitation/complete` notification.
  - Tool-enabled sampling — `tools` and `toolChoice` request parameters and
    `tool_use` / `tool_result` sampling content blocks.
  """

  @behaviour Anubis.Protocol.Behaviour

  alias Anubis.MCP.ElicitationSchema
  alias Anubis.Protocol.Schema
  alias Anubis.Protocol.V2025_06_18

  @version "2025-11-25"

  @capability_keys ~w(prompts tools resources logging completion tasks)

  @base_features V2025_06_18.supported_features()

  @features [:tasks, :url_elicitation, :sampling_tools | @base_features]

  @task_request_methods ~w(tasks/get tasks/result tasks/list tasks/cancel)

  @request_methods @task_request_methods ++ V2025_06_18.request_methods()

  @notification_methods [
    "notifications/tasks/status",
    "notifications/elicitation/complete"
    | V2025_06_18.notification_methods()
  ]

  # `mode` is optional for form requests (`mode?: "form"` upstream), so the two
  # shapes are alternatives rather than a dispatch on a required field.
  @elicitation_form_params %{
    "mode" => {:enum, ~w(form)},
    "message" => {:required, :string},
    "requestedSchema" => {:required, {:custom, {ElicitationSchema, :validate_peri, [:latest]}}}
  }

  @elicitation_url_params %{
    "mode" => {:required, {:literal, "url"}},
    "message" => {:required, :string},
    "elicitationId" => {:required, :string},
    "url" => {:required, {:custom, {ElicitationSchema, :validate_url, []}}}
  }

  @elicitation_complete_params %{
    "elicitationId" => {:required, :string}
  }

  # `content` stays `:map`: a multi-select returns a `string[]` value, and the
  # per-property check against `requestedSchema` is what actually constrains the
  # contents. Re-deriving it here would only duplicate `ElicitationSchema`.
  # The schema is shared by both modes; the no-content rule for URL mode is
  # enforced on the receiving side, in
  # `Anubis.Server.Session.ServerRequests.sanitize_elicitation_result/2`.
  @elicitation_result_schema %{
    "action" => {:required, {:enum, ~w(accept decline cancel)}},
    "content" => :map
  }

  @sampling_annotations_schema %{
    "audience" => {:list, {:enum, ~w(user assistant)}},
    "priority" => {:float, {:range, {0.0, 1.0}}},
    "lastModified" => :string
  }

  @sampling_icon_schema %{
    "src" => {:required, :string},
    "mimeType" => :string,
    "sizes" => {:list, :string},
    "theme" => {:enum, ~w(light dark)}
  }

  @sampling_tool_annotations_schema %{
    "title" => :string,
    "readOnlyHint" => :boolean,
    "destructiveHint" => :boolean,
    "idempotentHint" => :boolean,
    "openWorldHint" => :boolean
  }

  @sampling_tool_execution_schema %{
    "taskSupport" => {:enum, ~w(forbidden optional required)}
  }

  @sampling_json_object_schema %{
    "$schema" => :string,
    "type" => {:required, {:literal, "object"}},
    "properties" => :map,
    "required" => {:list, :string}
  }

  @sampling_tool_schema %{
    "name" => {:required, :string},
    "title" => :string,
    "description" => :string,
    "icons" => {:list, @sampling_icon_schema},
    "inputSchema" => {:required, @sampling_json_object_schema},
    "outputSchema" => @sampling_json_object_schema,
    "execution" => @sampling_tool_execution_schema,
    "annotations" => @sampling_tool_annotations_schema,
    "_meta" => :map
  }

  @sampling_tool_choice_schema %{
    "mode" => {:enum, ~w(auto required none)}
  }

  @sampling_text_content_schema %{
    "type" => {:required, {:literal, "text"}},
    "text" => {:required, :string},
    "annotations" => @sampling_annotations_schema,
    "_meta" => :map
  }

  @sampling_image_content_schema %{
    "type" => {:required, {:literal, "image"}},
    "data" => {:required, :string},
    "mimeType" => {:required, :string},
    "annotations" => @sampling_annotations_schema,
    "_meta" => :map
  }

  @sampling_audio_content_schema %{
    "type" => {:required, {:literal, "audio"}},
    "data" => {:required, :string},
    "mimeType" => {:required, :string},
    "annotations" => @sampling_annotations_schema,
    "_meta" => :map
  }

  @sampling_resource_link_schema %{
    "type" => {:required, {:literal, "resource_link"}},
    "uri" => {:required, :string},
    "name" => {:required, :string},
    "title" => :string,
    "description" => :string,
    "mimeType" => :string,
    "icons" => {:list, @sampling_icon_schema},
    "annotations" => @sampling_annotations_schema,
    "size" => {:integer, {:gte, 0}},
    "_meta" => :map
  }

  @sampling_text_resource_schema %{
    "uri" => {:required, :string},
    "text" => {:required, :string},
    "mimeType" => :string,
    "_meta" => :map
  }

  @sampling_blob_resource_schema %{
    "uri" => {:required, :string},
    "blob" => {:required, :string},
    "mimeType" => :string,
    "_meta" => :map
  }

  @sampling_embedded_resource_schema %{
    "type" => {:required, {:literal, "resource"}},
    "resource" => {:required, {:oneof, [@sampling_text_resource_schema, @sampling_blob_resource_schema]}},
    "annotations" => @sampling_annotations_schema,
    "_meta" => :map
  }

  @sampling_standard_content_schema {:oneof,
                                     [
                                       @sampling_text_content_schema,
                                       @sampling_image_content_schema,
                                       @sampling_audio_content_schema,
                                       @sampling_resource_link_schema,
                                       @sampling_embedded_resource_schema
                                     ]}

  @sampling_tool_use_content_schema %{
    "type" => {:required, {:literal, "tool_use"}},
    "id" => {:required, :string},
    "name" => {:required, :string},
    "input" => {:required, :map},
    "_meta" => :map
  }

  @sampling_tool_result_content_schema %{
    "type" => {:required, {:literal, "tool_result"}},
    "toolUseId" => {:required, :string},
    "content" => {:required, {:list, @sampling_standard_content_schema}},
    "structuredContent" => :map,
    "isError" => :boolean,
    "_meta" => :map
  }

  @sampling_content_schema {:oneof,
                            [
                              @sampling_text_content_schema,
                              @sampling_image_content_schema,
                              @sampling_audio_content_schema,
                              @sampling_tool_use_content_schema,
                              @sampling_tool_result_content_schema
                            ]}

  @sampling_message_schema %{
    "role" => {:required, {:enum, ~w(user assistant)}},
    "content" => {:required, {:custom, {__MODULE__, :validate_sampling_content, []}}},
    "_meta" => :map
  }

  @sampling_result_schema %{
    "role" => {:required, {:literal, "assistant"}},
    "content" => {:required, {:custom, {__MODULE__, :validate_sampling_content, []}}},
    "model" => {:required, :string},
    "stopReason" => :string,
    "_meta" => :map
  }

  @sampling_model_preferences_schema %{
    "hints" => {:list, %{"name" => :string}},
    "costPriority" => :float,
    "speedPriority" => :float,
    "intelligencePriority" => :float
  }

  @sampling_request_params_schema %{
    "messages" => {:required, {:custom, {__MODULE__, :validate_sampling_messages, []}}},
    "modelPreferences" => @sampling_model_preferences_schema,
    "systemPrompt" => :string,
    "includeContext" => {:enum, ~w(none thisServer allServers)},
    "temperature" => {:either, {:float, :integer}},
    "maxTokens" => {:required, {:either, {:float, :integer}}},
    "stopSequences" => {:list, :string},
    "metadata" => :map,
    "tools" => {:list, @sampling_tool_schema},
    "toolChoice" => @sampling_tool_choice_schema
  }

  @task_id_params %{
    "taskId" => {:required, :string}
  }

  @tasks_list_params %{
    "cursor" => :string
  }

  @task_augmentation_params %{
    "ttl" => {:integer, {:gte, 0}}
  }

  @task_status_notification_params %{
    "taskId" => {:required, :string},
    "status" => {:required, {:enum, ~w(working input_required completed failed cancelled)}},
    "statusMessage" => :string,
    "createdAt" => {:required, :string},
    "lastUpdatedAt" => {:required, :string},
    "ttl" => {:integer, {:gte, 0}},
    "pollInterval" => :integer
  }

  @impl true
  def era, do: V2025_06_18.era()

  @impl true
  def version, do: @version

  @impl true
  def supported_features, do: @features

  @impl true
  def supports_feature?(feature), do: feature in @features

  @impl true
  def transport_rules, do: V2025_06_18.transport_rules()

  @impl true
  def server_capabilities(capabilities) when is_map(capabilities) do
    Map.take(capabilities, @capability_keys)
  end

  @impl true
  def request_methods, do: @request_methods

  @impl true
  def notification_methods, do: @notification_methods

  @impl true
  def progress_params_schema do
    V2025_06_18.progress_params_schema()
  end

  @impl true
  def request_result_schema("sampling/createMessage"), do: @sampling_result_schema

  def request_result_schema("elicitation/create"), do: @elicitation_result_schema

  def request_result_schema(method), do: V2025_06_18.request_result_schema(method)

  @impl true
  def request_message_schema do
    {:multi, :method, branches} = V2025_06_18.request_message_schema()

    branches =
      Map.merge(
        branches,
        Map.new(@task_request_methods, fn method ->
          {method, Schema.request_branch(method, request_params_schema(method))}
        end)
      )

    tools_call_branch =
      Schema.request_branch("tools/call", Schema.with_progress_meta(request_params_schema("tools/call")))

    elicitation_branch =
      Schema.request_branch("elicitation/create", Schema.with_progress_meta(request_params_schema("elicitation/create")))

    sampling_branch =
      Schema.request_branch(
        "sampling/createMessage",
        Schema.with_progress_meta(request_params_schema("sampling/createMessage"))
      )

    branches =
      branches
      |> Map.put("tools/call", tools_call_branch)
      |> Map.put("elicitation/create", elicitation_branch)
      |> Map.put("sampling/createMessage", sampling_branch)

    {:multi, :method, branches}
  end

  @impl true
  def notification_message_schema do
    {:multi, :method, branches} = V2025_06_18.notification_message_schema()

    status_branch = Schema.notification_branch("notifications/tasks/status", @task_status_notification_params)

    complete_branch =
      Schema.notification_branch("notifications/elicitation/complete", @elicitation_complete_params)

    branches =
      branches
      |> Map.put("notifications/tasks/status", status_branch)
      |> Map.put("notifications/elicitation/complete", complete_branch)

    {:multi, :method, branches}
  end

  @impl true
  def request_params_schema(method) when method in ~w(tasks/get tasks/result tasks/cancel) do
    @task_id_params
  end

  def request_params_schema("tasks/list"), do: @tasks_list_params

  def request_params_schema("elicitation/create") do
    {:either, {@elicitation_form_params, @elicitation_url_params}}
  end

  def request_params_schema("sampling/createMessage"), do: @sampling_request_params_schema

  def request_params_schema("tools/call") do
    Map.put(V2025_06_18.request_params_schema("tools/call"), "task", @task_augmentation_params)
  end

  def request_params_schema(method) do
    V2025_06_18.request_params_schema(method)
  end

  @doc false
  @spec validate_sampling_content(term()) :: :ok | {:error, String.t(), keyword()}
  def validate_sampling_content(content) when is_map(content) do
    validate_sampling_content_with_schema(@sampling_content_schema, content)
  end

  def validate_sampling_content(content) when is_list(content) do
    validate_sampling_content_with_schema({:list, @sampling_content_schema}, content)
  end

  def validate_sampling_content(other) do
    {:error, "content must be a content block or a list of content blocks, got %{actual}", actual: inspect(other)}
  end

  @doc false
  @spec validate_sampling_messages(term()) :: :ok | {:error, String.t(), keyword()}
  def validate_sampling_messages(messages) do
    with {:ok, validated} <- validate_sampling_message_list(messages),
         :ok <- validate_sampling_roles(validated),
         :ok <- validate_tool_result_messages(validated) do
      validate_tool_use_followups(validated)
    end
  end

  @impl true
  def notification_params_schema("notifications/tasks/status"), do: @task_status_notification_params

  def notification_params_schema("notifications/elicitation/complete"), do: @elicitation_complete_params

  def notification_params_schema(method) do
    V2025_06_18.notification_params_schema(method)
  end

  defp validate_sampling_message_list(messages) when is_list(messages) do
    case Peri.validate({:list, @sampling_message_schema}, messages) do
      {:ok, validated} -> {:ok, validated}
      {:error, errors} -> {:error, format_sampling_errors(errors), []}
    end
  end

  defp validate_sampling_message_list(other) do
    {:error, "messages must be a list, got %{actual}", actual: inspect(other)}
  end

  defp validate_sampling_roles(messages) do
    messages
    |> Enum.with_index()
    |> Enum.find_value(fn {message, index} -> validate_sampling_role(message, index) end)
    |> case do
      nil -> :ok
      error -> error
    end
  end

  defp validate_sampling_role(message, index) do
    types = sampling_content_types(message)

    cond do
      "tool_use" in types and message["role"] != "assistant" ->
        sampling_error("message #{index}: tool_use content requires the assistant role")

      "tool_result" in types and message["role"] != "user" ->
        sampling_error("message #{index}: tool_result content requires the user role")

      "tool_result" in types and Enum.any?(types, &(&1 != "tool_result")) ->
        sampling_error("message #{index}: a message carrying tool_result content may contain only tool_result blocks")

      true ->
        nil
    end
  end

  defp validate_tool_result_messages(messages) do
    messages
    |> Enum.with_index()
    |> Enum.find_value(fn {message, index} ->
      if "tool_result" in sampling_content_types(message) do
        validate_tool_result_message(messages, index)
      end
    end)
    |> case do
      nil -> :ok
      error -> error
    end
  end

  defp validate_tool_result_message(_messages, 0) do
    sampling_error("message 0: tool_result content has no preceding assistant tool_use message")
  end

  defp validate_tool_result_message(messages, index) do
    previous = Enum.at(messages, index - 1)

    if previous["role"] != "assistant" or "tool_use" not in sampling_content_types(previous) do
      sampling_error(
        "message #{index}: tool_result content must immediately follow an assistant message containing tool_use content"
      )
    end
  end

  defp validate_tool_use_followups(messages) do
    messages
    |> Enum.with_index()
    |> Enum.find_value(fn {message, index} ->
      if message["role"] == "assistant" and "tool_use" in sampling_content_types(message) do
        validate_tool_use_followup(messages, message, index)
      end
    end)
    |> case do
      nil -> :ok
      error -> error
    end
  end

  defp validate_tool_use_followup(messages, message, index) do
    use_ids = tool_content_ids(message, "tool_use")
    next = Enum.at(messages, index + 1)

    cond do
      length(use_ids) != length(Enum.uniq(use_ids)) ->
        sampling_error("message #{index}: tool_use ids must be unique")

      is_nil(next) ->
        sampling_error(
          "message #{index}: assistant tool_use content must be followed by a user message containing matching tool_result content"
        )

      next["role"] != "user" ->
        sampling_error("message #{index}: assistant tool_use content must be followed by a user message")

      Enum.any?(sampling_content_types(next), &(&1 != "tool_result")) ->
        sampling_error(
          "message #{index + 1}: the message following assistant tool_use content may contain only tool_result content"
        )

      true ->
        validate_tool_result_ids(use_ids, next, index)
    end
  end

  defp validate_tool_result_ids(use_ids, next, index) do
    result_ids = tool_content_ids(next, "tool_result")

    cond do
      length(result_ids) != length(Enum.uniq(result_ids)) ->
        sampling_error("message #{index + 1}: tool_result toolUseId values must be unique")

      length(result_ids) != length(use_ids) or MapSet.new(result_ids) != MapSet.new(use_ids) ->
        sampling_error("message #{index + 1}: tool_result toolUseId values must exactly match the assistant tool_use ids")

      true ->
        nil
    end
  end

  defp sampling_content_types(%{"content" => content}) when is_list(content) do
    Enum.map(content, & &1["type"])
  end

  defp sampling_content_types(%{"content" => content}) when is_map(content), do: [content["type"]]
  defp sampling_content_types(_message), do: []

  defp tool_content_ids(message, type) do
    message
    |> Map.get("content", [])
    |> List.wrap()
    |> Enum.filter(&(&1["type"] == type))
    |> Enum.map(fn
      %{"toolUseId" => id} -> id
      %{"id" => id} -> id
    end)
  end

  defp sampling_error(message), do: {:error, message, []}

  defp validate_sampling_content_with_schema(schema, content) do
    case Peri.validate(schema, content) do
      {:ok, _validated} -> :ok
      {:error, errors} -> {:error, format_sampling_errors(errors), []}
    end
  end

  defp format_sampling_errors(errors) do
    errors
    |> List.wrap()
    |> Enum.map_join("; ", fn
      %Peri.Error{message: message, path: path} when path in [nil, []] -> message
      %Peri.Error{message: message, path: path} -> "#{Enum.join(path, ".")}: #{message}"
      other -> inspect(other)
    end)
  end
end
