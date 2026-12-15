defmodule Anubis.Transport.StreamableHTTP do
  @moduledoc """
  A transport implementation that uses Streamable HTTP as specified in MCP 2025-03-26.

  This transport communicates with MCP servers via HTTP POST requests for sending messages
  and optionally uses Server-Sent Events (SSE) for receiving streaming responses.

  ## Usage

      # Start the transport with a base URL
      {:ok, transport} = Anubis.Transport.StreamableHTTP.start_link(
        client: client_pid,
        base_url: "http://localhost:8000",
        mcp_path: "/mcp"
      )

      # Send a message
      :ok = Anubis.Transport.StreamableHTTP.send_message(transport, encoded_message)

  ## Session Management

  The transport automatically handles MCP session IDs via the `mcp-session-id` header:
  - Extracts session ID from server responses
  - Includes session ID in subsequent requests
  - Maintains session state throughout the connection lifecycle
  - Handles session expiration (404 responses) by reinitializing

  ## Response Handling

  Based on the response status and content type:
  - 202 Accepted: Message acknowledged, no immediate response
  - 200 OK with application/json: Single JSON response forwarded to client
  - 200 OK with text/event-stream: SSE stream parsed and events forwarded to client
  - 401 Unauthorized: Returns `{:error, {:authorization_required, Challenge.t()}}` with the original challenge
  - 403 Forbidden with `insufficient_scope`: Returns the authorization challenge for scope escalation
  - 404 Not Found: Session expired, triggers reinitialization

  ## SSE Support

  The transport can establish a separate GET connection for server-initiated messages.
  This allows the server to send requests and notifications without a client request.
  """

  @behaviour Anubis.Transport.Behaviour

  use GenServer
  use Anubis.Logging

  import Peri

  alias Anubis.Client.Authorization.Challenge
  alias Anubis.HTTP
  alias Anubis.Server.McpParam
  alias Anubis.SSE
  alias Anubis.SSE.Event
  alias Anubis.Telemetry
  alias Anubis.Transport.Behaviour, as: Transport

  @type t :: GenServer.server()
  @type params_t :: Enumerable.t(option)

  @type http_state :: %{
          session_id: String.t() | nil,
          last_event_id: String.t() | nil
        }

  @impl Transport
  @spec transport_init(keyword()) :: {:ok, http_state()} | {:error, term()}
  def transport_init(opts \\ []) do
    {:ok,
     %{
       session_id: Keyword.get(opts, :session_id),
       last_event_id: Keyword.get(opts, :last_event_id)
     }}
  end

  @impl Transport
  @spec parse(binary() | map(), http_state()) ::
          {:ok, [map()], http_state()} | {:error, term()}
  def parse(raw, state) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, %{} = message} ->
        {:ok, [message], state}

      {:ok, messages} when is_list(messages) ->
        if Enum.all?(messages, &is_map/1) do
          {:ok, messages, state}
        else
          {:error, :invalid_message}
        end

      {:error, _} ->
        {:error, :invalid_json}
    end
  end

  def parse(raw, state) when is_map(raw) do
    {:ok, [raw], state}
  end

  @impl Transport
  @spec encode(map(), http_state()) :: {:ok, binary(), http_state()} | {:error, term()}
  def encode(message, state) when is_map(message) do
    {:ok, JSON.encode!(message), state}
  rescue
    e ->
      {:error, {:encode_error, Exception.message(e)}}
  end

  @impl Transport
  @spec extract_metadata(term(), http_state()) :: map()
  def extract_metadata(headers, state) when is_list(headers) do
    session_id = find_header(headers, "mcp-session-id") || state.session_id

    %{
      transport: :streamable_http,
      session_id: session_id
    }
  end

  def extract_metadata(_raw_input, state) do
    %{
      transport: :streamable_http,
      session_id: state.session_id
    }
  end

  defp find_header(headers, name) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == String.downcase(name), do: value

      _ ->
        nil
    end)
  end

  @typedoc """
  The options for the Streamable HTTP transport.

  - `:base_url` - The base URL of the MCP server (e.g. http://localhost:8000) (required).
  - `:mcp_path` - The MCP endpoint path (e.g. /mcp) (default "/mcp").
  - `:client` - The client to send the messages to.
  - `:headers` - The headers to send with the HTTP requests.
  - `:transport_opts` - The underlying HTTP transport options.
  - `:http_options` - The underlying HTTP client options.
  - `:enable_sse` - Whether to establish a GET connection for server-initiated messages (default false).
  - `:finch_name` - The name of the `Finch` pool to use for requests (default `Anubis.Finch`). You must start this pool yourself.
  """
  @type option ::
          {:name, GenServer.name()}
          | {:client, GenServer.server()}
          | {:base_url, String.t()}
          | {:mcp_path, String.t()}
          | {:headers, map()}
          | {:transport_opts, keyword}
          | {:http_options, Finch.request_opts()}
          | {:enable_sse, boolean()}
          | {:finch_name, Finch.name()}
          | GenServer.option()

  defschema(:options_schema, %{
    name: {{:custom, &Anubis.genserver_name/1}, {:default, __MODULE__}},
    client: {:required, Anubis.get_schema(:process_name)},
    base_url: {:required, {:string, {:transform, &URI.new!/1}}},
    mcp_path: {:string, {:default, "/mcp"}},
    headers: {:map, {:default, %{}}},
    transport_opts: {:any, {:default, []}},
    http_options: {:any, {:default, []}},
    enable_sse: {:boolean, {:default, false}},
    finch_name: {:atom, {:default, Anubis.Finch}}
  })

  @impl Transport
  @spec start_link(params_t) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = options_schema!(opts)
    GenServer.start_link(__MODULE__, Map.new(opts), name: opts[:name])
  end

  @impl Transport
  def send_message(pid \\ __MODULE__, message, opts) when is_binary(message) do
    timeout = Keyword.get(opts, :timeout, 5000)
    GenServer.call(pid, {:send, message, timeout}, timeout)
  end

  @impl Transport
  def shutdown(pid \\ __MODULE__) do
    GenServer.cast(pid, :close_connection)
  end

  @impl Transport
  def supported_protocol_versions, do: ["2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28"]

  @impl GenServer
  def init(opts) do
    # Without this a supervisor shutdown kills us before terminate/2 can
    # end the session on the server.
    Process.flag(:trap_exit, true)

    state = %{
      client: opts.client,
      mcp_url: URI.append_path(opts.base_url, opts.mcp_path),
      headers: opts.headers,
      transport_opts: opts.transport_opts,
      http_options: opts.http_options,
      session_id: nil,
      protocol_version: nil,
      enable_sse: Map.get(opts, :enable_sse, false),
      finch_name: opts.finch_name,
      sse_task: nil,
      last_event_id: nil,
      active_request: nil
    }

    emit_telemetry(:init, state)
    {:ok, state, {:continue, :connect}}
  end

  @impl GenServer
  def handle_continue(:connect, state) do
    emit_telemetry(:connect, state)
    GenServer.cast(state.client, :connect)
    new_state = maybe_start_sse_connection(state)
    {:noreply, new_state}
  end

  @impl GenServer
  def handle_call({:send, message, timeout}, from, state) do
    emit_telemetry(:send, state, %{message_size: byte_size(message)})

    Logging.transport_event("sending_http_request", %{
      url: URI.to_string(state.mcp_url),
      size: byte_size(message),
      timeout: timeout
    })

    new_state = %{state | active_request: from}

    case send_http_request(new_state, message, timeout) do
      {:ok, response} ->
        Logging.transport_event("got_http_response", %{status: response.status})
        handle_response(response, new_state)

      {:error, {:authorization_required, _challenge}} = error ->
        {:reply, error, %{state | active_request: nil}}

      {:error, {:http_error, 404, _body}} when not is_nil(state.session_id) ->
        Logging.transport_event("session_expired", %{session_id: state.session_id})
        GenServer.cast(state.client, :session_expired)
        {:reply, {:error, :session_expired}, %{state | session_id: nil}}

      {:error, reason} ->
        Logging.transport_event("http_request_error", %{reason: inspect(reason)}, level: :error)

        log_error(reason)
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_cast(:close_connection, state) do
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info({:sse_event, event}, state) do
    {:noreply, handle_sse_event(event, state)}
  end

  @impl GenServer
  def handle_info({:sse_response_event, event}, state) do
    {:noreply, handle_sse_event(event, state)}
  end

  @impl GenServer
  def handle_info(:sse_response_complete, state) do
    if state.active_request, do: GenServer.reply(state.active_request, :ok)
    {:noreply, %{state | active_request: nil}}
  end

  @impl GenServer
  def handle_info({:sse_closed, reason}, state) do
    Logging.transport_event("sse_connection_closed", %{reason: reason})
    new_state = maybe_start_sse_connection(%{state | sse_task: nil})
    {:noreply, new_state}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) when state.sse_task != nil do
    if pid == state.sse_task do
      Logging.transport_event("sse_task_down", %{reason: reason})
      new_state = maybe_start_sse_connection(%{state | sse_task: nil})
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info(msg, state) do
    Logging.transport_event("unexpected_message", %{message: msg})
    {:noreply, state}
  end

  @impl GenServer
  def terminate(reason, state) do
    if state.sse_task, do: Process.exit(state.sse_task, :kill)
    if state.session_id, do: delete_session(state)

    emit_telemetry(:terminate, state, %{reason: reason})
  end

  # Private functions

  defp send_http_request(state, message, timeout) do
    # Per the MCP Streamable HTTP spec, every POST MUST advertise both
    # application/json and text/event-stream so the server may reply with either
    # a single JSON response or an SSE stream. This includes the initialize
    # request, which is sent before a session exists. The session id is still
    # only attached once established via put_session_header/2 below.
    stateless = stateless_headers(message)

    headers =
      state.headers
      |> Map.put("accept", "application/json, text/event-stream")
      |> Map.put("content-type", "application/json")
      |> put_session_header(state.session_id)
      |> put_protocol_version_header(state.protocol_version)
      |> Map.merge(stateless)

    # Set receive_timeout, ensuring it takes precedence over any default in http_options
    # Only pass valid Finch.request options (receive_timeout, pool_timeout, request_timeout)
    # transport_opts are for Finch pool config at startup, not for individual requests
    options = Keyword.put(state.http_options, :receive_timeout, timeout)

    url = URI.to_string(state.mcp_url)

    Logging.transport_event("http_request", %{
      method: :post,
      url: url,
      headers: headers,
      timeout: timeout
    })

    request = HTTP.build(:post, url, headers, message)

    request
    |> HTTP.follow_redirect(state.finch_name, options)
    |> case do
      {:ok, %{status: status} = response} when status in 200..299 ->
        {:ok, response}

      {:ok, %{status: status, headers: headers, body: body}} when status in [401, 403] ->
        challenge = Challenge.from_response(url, status, headers)

        if status == 401 or challenge.error == "insufficient_scope" do
          {:error, {:authorization_required, challenge}}
        else
          {:error, {:http_error, status, body}}
        end

      {:ok, %{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} = error ->
        Logging.transport_event("http_request_failed", %{reason: reason}, level: :error)

        error
    end
  end

  defp handle_response(%{headers: headers, body: body, status: status}, state) do
    new_state =
      state
      |> update_session_id(headers)
      |> maybe_start_sse_on_session_acquired(state)

    Logging.transport_event("http_response", %{
      status: status,
      content_type: get_content_type(headers),
      body_size: byte_size(body),
      has_session: not is_nil(new_state.session_id)
    })

    case {status, get_content_type(headers)} do
      {202, _} ->
        {:reply, :ok, %{new_state | active_request: nil}}

      {_, "application/json"} ->
        new_state = forward_to_client(body, new_state)
        {:reply, :ok, %{new_state | active_request: nil}}

      {_, "text/event-stream"} ->
        stream_sse_response(body, new_state)
        {:noreply, new_state}

      {_, content_type} ->
        {:reply, {:error, {:unsupported_content_type, content_type}}, %{new_state | active_request: nil}}
    end
  end

  defp forward_to_client(message, %{client: client} = state) do
    emit_telemetry(:receive, state, %{message_size: byte_size(message)})
    GenServer.cast(client, {:response, message})
    maybe_store_protocol_version(state, message)
  end

  # Per MCP 2025-06-18, once the server has answered initialize the client
  # MUST send the negotiated protocol version on the MCP-Protocol-Version
  # header of every subsequent request. The transport learns it from the
  # initialize response as it flows through to the client.
  defp maybe_store_protocol_version(%{protocol_version: nil} = state, message) do
    case JSON.decode(message) do
      {:ok, %{"result" => %{"protocolVersion" => version}}} when is_binary(version) ->
        %{state | protocol_version: version}

      _ ->
        state
    end
  end

  defp maybe_store_protocol_version(state, _message), do: state

  defp stream_sse_response(body, state) do
    parent = self()

    Task.start(fn ->
      body
      |> SSE.Parser.run()
      |> Enum.each(fn event ->
        send(parent, {:sse_response_event, event})
      end)

      send(parent, :sse_response_complete)
    end)
  rescue
    e ->
      Logging.transport_event("sse_parse_error", %{error: e}, level: :warning)

      if state.active_request do
        GenServer.reply(state.active_request, {:error, :sse_parse_error})
      end
  end

  defp handle_sse_event({:error, :halted}, state) do
    Logging.transport_event("sse_halted", "SSE stream ended")
    state
  end

  defp handle_sse_event(%Event{data: data, id: id}, state) do
    new_state = if id, do: %{state | last_event_id: id}, else: state
    forward_to_client(data, new_state)
  end

  defp handle_sse_event(event, state) do
    Logging.transport_event("unknown_sse_event", event, level: :warning)
    state
  end

  defp put_session_header(headers, nil), do: headers

  defp put_session_header(headers, session_id), do: Map.put(headers, "mcp-session-id", session_id)

  # Mirrors the body into the headers the stateless binding requires: the
  # headers must agree with the body by specification, so the body is the only
  # source of truth and is decoded here per outbound request. This side of the
  # mirror is `Anubis.Server.Transport.StreamableHTTP.StatelessBinding.validate_headers/3`
  # (which compares these headers against the decoded body) - keep them in sync.
  # A message without the stateless _meta version is legacy and gets nothing
  # here, so the learned MCP-Protocol-Version (from initialize) still applies.
  @protocol_version_key Anubis.Protocol.Schema.protocol_version_key()

  defp stateless_headers(message) do
    case JSON.decode(message) do
      {:ok, %{"method" => method, "params" => %{"_meta" => %{@protocol_version_key => version}} = params}}
      when is_binary(method) and is_binary(version) ->
        maybe_put_mcp_name(%{"mcp-protocol-version" => version, "mcp-method" => method}, method, params)

      _legacy_or_invalid ->
        %{}
    end
  end

  # The server compares Mcp-Name against params.name for tools/call and
  # prompts/get, and params.uri for resources/read.
  defp maybe_put_mcp_name(headers, method, params) when method in ~w(tools/call prompts/get) do
    Map.put(headers, "mcp-name", encode_header_value(params["name"]))
  end

  defp maybe_put_mcp_name(headers, "resources/read", params) do
    Map.put(headers, "mcp-name", encode_header_value(params["uri"]))
  end

  defp maybe_put_mcp_name(headers, _method, _params), do: headers

  # One codec with the server side (open question 1): the same module the
  # server decodes with is aliased here, so the sentinel stays symmetric.
  defp encode_header_value(value) when is_binary(value), do: McpParam.encode_header_value(value)

  # unreachable: the schema requires name/uri on the mirror methods
  defp encode_header_value(_), do: nil

  defp put_protocol_version_header(headers, nil), do: headers

  defp put_protocol_version_header(headers, version), do: Map.put(headers, "mcp-protocol-version", version)

  defp update_session_id(state, headers) do
    case get_header(headers, "mcp-session-id") do
      nil -> state
      session_id -> %{state | session_id: session_id}
    end
  end

  defp get_header(headers, name) do
    headers
    |> Enum.find(fn {key, _} -> String.downcase(key) == String.downcase(name) end)
    |> case do
      {_, value} -> value
      nil -> nil
    end
  end

  defp get_content_type(headers) do
    headers
    |> get_header("content-type")
    |> case do
      nil -> "application/json"
      value -> value |> String.split(";") |> List.first() |> String.trim()
    end
  end

  defp emit_telemetry(event, state, extra_metadata \\ %{}) do
    metadata = %{
      transport: :streamable_http,
      mcp_url: URI.to_string(state.mcp_url),
      client: state.client
    }

    event_name =
      case event do
        :init -> Telemetry.event_transport_init()
        :connect -> Telemetry.event_transport_connect()
        :send -> Telemetry.event_transport_send()
        :receive -> Telemetry.event_transport_receive()
        :terminate -> Telemetry.event_transport_terminate()
      end

    Telemetry.execute(
      event_name,
      %{system_time: System.system_time()},
      Map.merge(metadata, extra_metadata)
    )
  end

  defp log_error({:http_error, status, body}) do
    Logging.transport_event("http_error", %{status: status, body: body}, level: :error)
  end

  defp log_error(reason) do
    Logging.transport_event("request_error", %{reason: reason}, level: :error)
  end

  # Additional helper functions for SSE support

  defp maybe_start_sse_connection(%{enable_sse: false} = state), do: state

  defp maybe_start_sse_connection(%{enable_sse: true, session_id: nil} = state), do: state

  defp maybe_start_sse_connection(%{enable_sse: true, sse_task: task} = state) when not is_nil(task), do: state

  defp maybe_start_sse_connection(%{enable_sse: true} = state) do
    pid = start_sse_task(state)
    %{state | sse_task: pid}
  end

  defp maybe_start_sse_on_session_acquired(%{session_id: nil} = new_state, _old_state), do: new_state

  defp maybe_start_sse_on_session_acquired(new_state, %{session_id: nil}) do
    maybe_start_sse_connection(new_state)
  end

  defp maybe_start_sse_on_session_acquired(new_state, _old_state), do: new_state

  defp start_sse_task(state) do
    parent = self()
    {:ok, pid} = Task.start(fn -> run_sse_task(parent, state) end)
    Process.monitor(pid)
    pid
  end

  defp run_sse_task(parent, state) do
    opts =
      state.http_options
      |> Keyword.put(:dest, self())
      |> Keyword.put(:finch_name, state.finch_name)

    state.mcp_url
    |> URI.to_string()
    |> SSE.connect(build_sse_headers(state), opts)
    |> Enum.each(&send(parent, {:sse_event, &1}))

    send(parent, {:sse_closed, :normal})
  end

  defp build_sse_headers(state) do
    state.headers
    |> Map.put("accept", "text/event-stream")
    |> put_session_header(state.session_id)
    |> put_protocol_version_header(state.protocol_version)
    |> put_last_event_id_header(state.last_event_id)
  end

  defp delete_session(state) do
    headers =
      state.headers
      |> put_session_header(state.session_id)
      |> put_protocol_version_header(state.protocol_version)

    options = state.http_options

    request =
      HTTP.build(:delete, URI.to_string(state.mcp_url), headers, nil)

    case HTTP.follow_redirect(request, state.finch_name, options) do
      {:ok, %{status: status}} when status in [200, 405] ->
        :ok

      error ->
        Logging.transport_event("session_delete_failed", %{error: error}, level: :debug)

        :ok
    end
  end

  defp put_last_event_id_header(headers, nil), do: headers

  defp put_last_event_id_header(headers, event_id), do: Map.put(headers, "last-event-id", event_id)
end
