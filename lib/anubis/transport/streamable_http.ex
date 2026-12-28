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

  ## Concurrent Requests

  The transport sends the `initialize` and `server/discover` handshake requests one at a
  time, and answers the send once the server has replied. Every other request goes out on
  its own when it can't depend on an earlier answer:

  1. A request that carries the protocol version in its `_meta` needs no session, so the
     transport posts it from its own task right away.
  2. Any other request waits until the server has answered `initialize`, so that the
     session ID and the protocol version are on it. After that, the transport posts it
     from its own task too.

  A request posted from its own task answers the send with `:ok` as soon as the task
  starts, so one slow request never holds up another. The response reaches the client
  like any other response. If the post fails or the task crashes, the transport casts
  `{:send_failed, request_id, reason}` to the client.

  If the session changes while a request is in flight, the transport still delivers that
  request's response or failure, but the old session's response doesn't change the new
  session's ID.

  The tasks run under a `Task.Supervisor` that the transport starts and links to itself,
  so the tasks stop with the transport. If that supervisor stops, the transport stops
  too. You can pass your own with the `:task_supervisor` option instead.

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

  defmodule Post do
    @moduledoc false

    @enforce_keys [:request_id, :session_id]
    defstruct @enforce_keys

    @type t :: %__MODULE__{request_id: String.t() | integer(), session_id: String.t() | nil}
  end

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
  - `:http_options` - The underlying HTTP client options. A request's `:timeout` sets both `:receive_timeout` and `:request_timeout`, so a response that keeps streaming can't outlive its request. A `:request_timeout` that you set here wins.
  - `:enable_sse` - Whether to establish a GET connection for server-initiated messages (default false).
  - `:finch_name` - The name of the `Finch` pool to use for requests (default `Anubis.Finch`). You must start this pool yourself.
  - `:task_supervisor` - The name of a `Task.Supervisor` to post requests from (optional). By default the transport starts its own. You can't give this supervisor a `:max_children` limit, because the transport crashes when the supervisor refuses a task. The transport doesn't stop that supervisor's tasks when the transport stops.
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
          | {:task_supervisor, GenServer.name()}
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
    finch_name: {:atom, {:default, Anubis.Finch}},
    task_supervisor: {:custom, &Anubis.genserver_name/1}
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
      task_supervisor: start_task_supervisor(opts),
      posts: %{}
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
  def handle_call({:send, message, timeout}, _from, state) do
    emit_telemetry(:send, state, %{message_size: byte_size(message)})

    Logging.transport_event("sending_http_request", %{
      url: URI.to_string(state.mcp_url),
      size: byte_size(message),
      timeout: timeout
    })

    case classify_send(message, state) do
      {:concurrent, request_id} -> post_concurrently(state, message, timeout, request_id)
      :serial -> post_serially(state, message, timeout)
    end
  end

  @impl GenServer
  def handle_cast(:close_connection, state) do
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info({ref, result}, state) when is_map_key(state.posts, ref) do
    Process.demonitor(ref, [:flush])
    {post, posts} = Map.pop(state.posts, ref)
    {reply, new_state} = parse_post_response(result, post, %{state | posts: posts})
    report_post_failure(reply, post.request_id, new_state.client)
    {:noreply, new_state}
  end

  # Private functions

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_map_key(state.posts, ref) do
    {post, posts} = Map.pop(state.posts, ref)
    details = %{reason: inspect(reason)}
    Logging.transport_event("http_request_crashed", details, level: :error)
    report_post_failure({:error, {:request_crashed, reason}}, post.request_id, state.client)
    {:noreply, %{state | posts: posts}}
  end

  @impl GenServer
  def handle_info({:EXIT, pid, reason}, %{task_supervisor: pid} = state) do
    Logging.transport_event("task_supervisor_down", %{reason: reason}, level: :error)
    {:stop, reason, state}
  end

  @impl GenServer
  def handle_info({:sse_event, event}, state) do
    {:noreply, handle_sse_event(event, state)}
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

  defp prepare_post(state, message, timeout) do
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
    options =
      state.http_options
      |> Keyword.put(:receive_timeout, timeout)
      |> Keyword.put_new(:request_timeout, timeout)

    url = URI.to_string(state.mcp_url)

    Logging.transport_event("http_request", %{
      method: :post,
      url: url,
      headers: headers,
      timeout: timeout
    })

    request = HTTP.build(:post, url, headers, message)
    finch_name = state.finch_name

    fn -> post(request, url, finch_name, options) end
  end

  defp post(request, url, finch_name, options) do
    request
    |> HTTP.follow_redirect(finch_name, options)
    |> case do
      {:ok, %{status: status} = response} when status in 200..299 ->
        parse_body(response)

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

  defp parse_body(%{status: 202} = response), do: {:ok, response, []}

  defp parse_body(response) do
    response.headers
    |> get_content_type()
    |> parse_body(response)
  end

  defp parse_body("application/json", response), do: {:ok, response, [%Event{data: response.body}]}

  defp parse_body("text/event-stream", response) do
    events =
      response.body
      |> SSE.Parser.run()
      |> Enum.to_list()

    {:ok, response, events}
  rescue
    e ->
      Logging.transport_event("sse_parse_error", %{error: e}, level: :warning)
      {:error, :sse_parse_error}
  end

  defp parse_body(content_type, _response), do: {:error, {:unsupported_content_type, content_type}}

  defp start_task_supervisor(%{task_supervisor: task_supervisor}), do: task_supervisor

  defp start_task_supervisor(_opts) do
    {:ok, task_supervisor} = Task.Supervisor.start_link()
    task_supervisor
  end

  defp post_concurrently(state, message, timeout, request_id) do
    send_post = prepare_post(state, message, timeout)
    task = Task.Supervisor.async_nolink(state.task_supervisor, send_post)
    post = %Post{request_id: request_id, session_id: state.session_id}
    posts = Map.put(state.posts, task.ref, post)
    {:reply, :ok, %{state | posts: posts}}
  end

  defp post_serially(state, message, timeout) do
    send_post = prepare_post(state, message, timeout)
    result = send_post.()
    {reply, new_state} = parse_response(result, state)

    {:reply, reply, new_state}
  end

  defp report_post_failure(:ok, _request_id, _client), do: :ok

  defp report_post_failure({:error, reason}, request_id, client) do
    GenServer.cast(client, {:send_failed, request_id, reason})
  end

  defp parse_post_response(result, %Post{session_id: session_id}, %{session_id: session_id} = state),
    do: parse_response(result, state)

  defp parse_post_response(result, _post, state), do: parse_stale_response(result, state)

  defp parse_stale_response({:ok, _response, events}, state) do
    Logging.transport_event("stale_session_response", %{session_id: state.session_id})
    forwarded_state = forward_events(state, events)
    {:ok, forwarded_state}
  end

  defp parse_stale_response({:error, reason}, state), do: log_request_error(reason, state)

  defp parse_response({:ok, response, events}, state) do
    Logging.transport_event("got_http_response", %{status: response.status})

    forwarded_state =
      state
      |> track_session(response)
      |> forward_events(events)

    {:ok, forwarded_state}
  end

  defp parse_response({:error, {:authorization_required, _challenge}} = error, state), do: {error, state}

  defp parse_response({:error, {:http_error, 404, _body} = reason}, %{session_id: nil} = state),
    do: log_request_error(reason, state)

  defp parse_response({:error, {:http_error, 404, _body}}, state) do
    Logging.transport_event("session_expired", %{session_id: state.session_id})
    GenServer.cast(state.client, :session_expired)
    {{:error, :session_expired}, %{state | session_id: nil}}
  end

  defp parse_response({:error, reason}, state), do: log_request_error(reason, state)

  defp log_request_error(reason, state) do
    details = %{reason: inspect(reason)}
    Logging.transport_event("http_request_error", details, level: :error)
    log_error(reason)
    {{:error, reason}, state}
  end

  defp track_session(state, %{headers: headers, body: body, status: status}) do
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

    new_state
  end

  defp forward_events(state, events), do: Enum.reduce(events, state, &handle_sse_event/2)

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
  @handshake_methods ["initialize", "server/discover"]

  defp stateless_headers(message) do
    case JSON.decode(message) do
      {:ok, %{"method" => method, "params" => %{"_meta" => %{@protocol_version_key => version}} = params}}
      when is_binary(method) and is_binary(version) ->
        maybe_put_mcp_name(%{"mcp-protocol-version" => version, "mcp-method" => method}, method, params)

      _legacy_or_invalid ->
        %{}
    end
  end

  # Additional helper functions for SSE support

  defp classify_send(message, state) do
    message
    |> JSON.decode()
    |> classify_decoded_message(state)
  end

  defp classify_decoded_message({:ok, %{"method" => method}}, _state) when method in @handshake_methods, do: :serial

  defp classify_decoded_message({:ok, %{"id" => id, "params" => %{"_meta" => %{@protocol_version_key => _}}}}, _state),
    do: {:concurrent, id}

  defp classify_decoded_message({:ok, %{"id" => _id, "method" => _method}}, %{protocol_version: nil}), do: :serial

  defp classify_decoded_message({:ok, %{"id" => id, "method" => _method}}, _state), do: {:concurrent, id}

  defp classify_decoded_message(_decoded, _state), do: :serial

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
