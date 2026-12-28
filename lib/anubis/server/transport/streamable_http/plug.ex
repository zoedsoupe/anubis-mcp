if Code.ensure_loaded?(Plug) do
  defmodule Anubis.Server.Transport.StreamableHTTP.Plug do
    @moduledoc """
    A Plug implementation for the Streamable HTTP transport.

    This plug handles the MCP Streamable HTTP protocol as specified in MCP 2025-03-26.
    It provides a single endpoint that supports both GET and POST methods:

    - GET: Opens an SSE stream for server-to-client communication
    - POST: Handles JSON-RPC messages from client to server
    - DELETE: Closes a session

    ## Usage in Phoenix Router

        pipeline :mcp do
          plug :accepts, ["json"]
        end

        scope "/mcp" do
          pipe_through :mcp
          forward "/", to: Anubis.Server.Transport.StreamableHTTP.Plug, server: :your_server_name
        end

    ## Configuration Options

    - `:server` - The server process name (required)
    - `:session_header` - Custom header name for session ID (default: "mcp-session-id")
    - `:request_timeout` - Request timeout in milliseconds (default: 30000)
    - `:subscriber_metadata` - A 1-arity function `(Plug.Conn.t() -> map())` called
      when an SSE stream is opened. Its return value is stored verbatim as the
      subscriber's opaque metadata (see
      `Anubis.Server.Transport.StreamableHTTP.register_sse_handler/3`) and can later
      be selected on with `send_message_to_subscribers/4` and `handler_count/2`.
      Tag subscribers by tenant, user, feature scope, etc. derived from the request.
      Defaults to `fn _conn -> %{} end`. Use a remote function capture
      (`&MyApp.sse_metadata/1`) so it survives compile-time plug option escaping.
    - `:allowed_origins` - Origins allowed in the `Origin` request header. This
      defaults to `[:loopback]`, accepting loopback origins (`localhost`,
      `127.0.0.0/8` and `::1`) on any port. Pass a list of serialized origins,
      for example
      `["https://app.example.com", "https://admin.example.com:8443"]`, to
      allow production browser clients. `:same_origin` is an explicit opt-in,
      alone or alongside explicit origins, that compares `Origin` against the
      request host, scheme and port. Only enable it when those values come from
      a trusted source: proxies must not pass through untrusted forwarding
      headers, and explicit allowlists are preferred. An absent `Origin` header
      is allowed. A present invalid, `null`, or repeated header is rejected with
      HTTP 403 before the request is dispatched. This validates origins only;
      it does not add CORS response headers.
    """

    @behaviour Plug

    use Anubis.Logging

    import Plug.Conn

    alias Anubis.MCP.Error
    alias Anubis.MCP.ID
    alias Anubis.MCP.Message
    alias Anubis.Server.Authorization
    alias Anubis.Server.Handlers
    alias Anubis.Server.Registry
    alias Anubis.Server.Stateless
    alias Anubis.Server.Supervisor, as: ServerSupervisor
    alias Anubis.Server.Transport.Session
    alias Anubis.Server.Transport.StreamableHTTP
    alias Anubis.Server.Transport.StreamableHTTP.ResponseStream
    alias Anubis.Server.Transport.StreamableHTTP.StatelessBinding
    alias Anubis.SSE.Streaming
    alias Anubis.Telemetry
    alias Plug.Conn.Unfetched

    require Message

    @default_session_header "mcp-session-id"
    @default_timeout 30_000
    @default_allowed_origins [:loopback]

    # Plug callbacks

    @doc """
    Builds transport options from a keyword list with a required `:server`.

    Applies the default session header, timeout and subscriber metadata callback.
    Raises `KeyError` when `:server` is absent.
    """
    @impl Plug
    def init(opts) do
      server = Keyword.fetch!(opts, :server)
      session_header = Keyword.get(opts, :session_header, @default_session_header)
      request_timeout = Keyword.get(opts, :request_timeout, @default_timeout)
      subscriber_metadata = Keyword.get(opts, :subscriber_metadata, &__MODULE__.default_subscriber_metadata/1)
      allowed_origins = opts |> Keyword.get(:allowed_origins, @default_allowed_origins) |> normalize_allowed_origins!()

      %{
        server: server,
        session_header: session_header,
        timeout: request_timeout,
        subscriber_metadata: subscriber_metadata,
        allowed_origins: allowed_origins
      }
    end

    @doc false
    @spec default_subscriber_metadata(Plug.Conn.t()) :: %{}
    def default_subscriber_metadata(_conn), do: %{}

    @doc false
    @spec resolve_subscriber_metadata(map(), Plug.Conn.t()) :: map()
    def resolve_subscriber_metadata(opts, conn) do
      fun = Map.get(opts, :subscriber_metadata, &__MODULE__.default_subscriber_metadata/1)

      case fun.(conn) do
        metadata when is_map(metadata) ->
          metadata

        other ->
          Logging.transport_event(
            "invalid_subscriber_metadata",
            %{returned: inspect(other)},
            level: :warning
          )

          %{}
      end
    end

    @doc """
    Authorizes an HTTP request and dispatches it to its protocol-era binding.

    Takes options returned by `init/1` and returns the response connection.
    Serves OAuth resource metadata on its well-known path; other requests use
    the declared protocol versions, with duplicate version headers rejected
    when the server supports the stateless era.
    """
    @impl Plug
    def call(conn, opts) do
      if origin_allowed?(conn, Map.get(opts, :allowed_origins, @default_allowed_origins)) do
        dispatch_request(conn, opts)
      else
        reject_origin(conn)
      end
    end

    defp dispatch_request(conn, opts) do
      opts = resolve_runtime_config(opts)

      if conn.request_path == "/.well-known/oauth-protected-resource" do
        handle_well_known(conn, opts)
      else
        authorize_and_handle_request(conn, opts)
      end
    end

    defp authorize_and_handle_request(conn, opts) do
      case authorize(conn, opts) do
        {:ok, conn, claims} ->
          opts
          |> Map.put(:auth_claims, claims)
          |> then(&handle_request(conn, &1))

        {:halt, conn} ->
          conn
      end
    end

    # Per MCP 2025-06-18, clients send the negotiated protocol version on the
    # MCP-Protocol-Version header of every request after initialize; an absent
    # header means 2025-03-26. A stateless version is served by its own binding.
    defp handle_request(conn, opts) do
      declared_versions = supported_protocol_versions(opts.server)

      case StatelessBinding.classify(conn, declared_versions) do
        :legacy ->
          handle_legacy_request(conn, opts)

        {:stateless, version} ->
          context = build_request_context(conn, Map.get(opts, :auth_claims))
          StatelessBinding.call(conn, version, context, opts)

        :repeated ->
          StatelessBinding.send_repeated_version(conn, opts)

        {:unsupported, version} ->
          Logging.transport_event("unsupported_protocol_version", %{version: version}, level: :warning)

          if StatelessBinding.serves_stateless?(declared_versions) do
            StatelessBinding.send_unsupported(conn, version, declared_versions, opts)
          else
            send_error(conn, 400, "Unsupported MCP-Protocol-Version: #{version}")
          end
      end
    end

    defp handle_legacy_request(conn, opts) do
      case conn.method do
        "GET" -> handle_get(conn, opts)
        "POST" -> handle_post(conn, opts)
        "DELETE" -> handle_delete(conn, opts)
        _ -> send_error(conn, 405, "Method not allowed")
      end
    end

    # A server module without `supported_protocol_versions/0` serves only the
    # session-oriented era.
    defp supported_protocol_versions(server) do
      if Anubis.exported?(server, :supported_protocol_versions, 0) do
        server.supported_protocol_versions()
      else
        Anubis.Protocol.Registry.legacy_versions()
      end
    end

    defp resolve_runtime_config(%{server: server} = opts) do
      session_config = ServerSupervisor.get_session_config(server)
      auth_config = ServerSupervisor.get_authorization_config(server)

      Map.merge(opts, %{
        registry_mod: session_config.registry_mod,
        registry_name: Registry.registry_name(server),
        transport: Registry.transport_name(server, :streamable_http),
        authorization: auth_config
      })
    end

    # GET request handler - establishes SSE connection

    defp handle_get(conn, %{transport: transport, session_header: session_header} = opts) do
      if wants_sse?(conn) do
        session_id = get_or_create_session_id(conn, session_header)
        metadata = resolve_subscriber_metadata(opts, conn)
        resume_from = parse_last_event_id(conn)
        {event_store, retry} = StreamableHTTP.resumability_config(transport)
        keepalive_interval = StreamableHTTP.keepalive_interval(transport)

        case StreamableHTTP.register_sse_handler(transport, session_id, metadata) do
          :ok ->
            params =
              opts
              |> Map.put(:session_id, session_id)
              |> Map.put(:resume_from, resume_from)
              |> Map.put(:event_store, event_store)
              |> Map.put(:retry, retry)
              |> Map.put(:keepalive_interval, keepalive_interval)

            start_sse_streaming(conn, params)

          {:error, reason} ->
            Logging.transport_event("sse_registration_failed", %{reason: reason}, level: :error)

            send_error(conn, 500, "Could not establish SSE connection")
        end
      else
        send_error(conn, 406, "Accept header must include text/event-stream")
      end
    end

    # Parses the client's resumption cursor from the `Last-Event-ID` header.
    # Returns the event id as a non-negative integer, or `nil` when the header is
    # absent or not a well-formed cursor issued by this transport.
    defp parse_last_event_id(conn) do
      case get_req_header(conn, "last-event-id") do
        [value | _] ->
          case Integer.parse(value) do
            {id, ""} when id >= 0 -> id
            _ -> nil
          end

        [] ->
          nil
      end
    end

    # POST request handler - processes MCP messages directly to Session

    defp handle_post(conn, %{session_header: session_header} = opts) do
      with :ok <- validate_accept_header(conn),
           {:ok, body, conn} <- maybe_read_request_body(conn, opts) do
        case maybe_parse_messages(body, opts.server) do
          {:ok, [message]} ->
            session_id = determine_session_id(conn, session_header, message)
            context = build_request_context(conn, Map.get(opts, :auth_claims))

            Logging.transport_event("parsed_messages", %{
              method: message["method"],
              id: message["id"],
              session_id: session_id
            })

            process_message(conn, message, session_id, context, opts)

          {:ok, _batch} ->
            send_jsonrpc_error(
              conn,
              Error.protocol(:invalid_request, %{message: "Batched requests are not supported"}),
              nil
            )

          {:error, reason} ->
            send_parse_failure(conn, body, reason)
        end
      else
        {:error, :invalid_accept_header} ->
          send_error(
            conn,
            406,
            "Not Acceptable: Client must accept application/json"
          )

        {:error, reason} ->
          Logging.transport_event("request_error", %{reason: reason}, level: :error)

          send_jsonrpc_error(
            conn,
            Error.protocol(:internal_error, %{reason: reason}),
            nil
          )
      end
    end

    defp send_parse_failure(conn, body, reason) do
      case reason do
        :parse_error ->
          send_jsonrpc_error(
            conn,
            Error.protocol(:parse_error, %{message: "Parse error"}),
            nil
          )

        :invalid_json ->
          send_jsonrpc_error(
            conn,
            Error.protocol(:parse_error, %{message: "Invalid JSON"}),
            nil
          )

        :invalid_request ->
          send_jsonrpc_error(
            conn,
            Error.protocol(:invalid_request, %{message: "Invalid Request"}),
            extract_request_id_from_body(body)
          )

        :method_not_found ->
          send_jsonrpc_error(
            conn,
            Error.protocol(:method_not_found, %{message: "Method not found"}),
            extract_request_id_from_body(body)
          )

        other ->
          Logging.transport_event("request_error", %{reason: other}, level: :error)

          send_jsonrpc_error(
            conn,
            Error.protocol(:internal_error, %{reason: other}),
            nil
          )
      end
    end

    defp process_message(conn, message, session_id, context, opts) do
      cond do
        Stateless.request?(message) ->
          error =
            Error.protocol(:header_mismatch, %{
              message: "MCP-Protocol-Version must select the stateless version declared in the request body"
            })

          send_jsonrpc_error(conn, error, extract_request_id(message))

        Message.is_notification(message) ->
          handle_notification_message(conn, message, session_id, context, opts)

        Message.is_response(message) or Message.is_error(message) ->
          handle_response_message(conn, message, session_id, context, opts)

        Message.is_request(message) ->
          handle_request_message(conn, message, session_id, context, opts)

        true ->
          send_jsonrpc_error(
            conn,
            Error.protocol(:invalid_request, %{message: "Invalid message type"}),
            nil
          )
      end
    end

    defp handle_notification_message(conn, message, session_id, context, opts) do
      case find_or_restore_session(opts, session_id, context) do
        {:ok, session_pid} ->
          Session.dispatch_notification(session_pid, message, context)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(202, "{}")

        {:error, _} ->
          send_error(conn, 404, "Session not found")
      end
    end

    defp handle_response_message(conn, message, session_id, context, opts) do
      case find_or_restore_session(opts, session_id, context) do
        {:ok, session_pid} ->
          Session.dispatch_response(session_pid, message, context)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(202, "{}")

        {:error, _} ->
          send_error(conn, 404, "Session not found")
      end
    end

    defp handle_request_message(conn, message, session_id, context, opts) do
      case find_or_create_session(opts, session_id, message, context) do
        {:ok, session_pid} ->
          if wants_sse?(conn) do
            handle_sse_request(conn, session_pid, message, session_id, context, opts)
          else
            handle_json_request(conn, session_pid, message, session_id, context, opts)
          end

        {:error, reason} ->
          if reason == :not_found do
            send_error(conn, 404, "Session not found")
          else
            send_jsonrpc_error(
              conn,
              Error.wrap_reason(reason),
              extract_request_id(message)
            )
          end
      end
    end

    defp handle_json_request(conn, session_pid, message, session_id, context, %{session_header: session_header} = opts) do
      case Session.dispatch_request(session_pid, message, context, timeout: opts.timeout) do
        {:ok, response} when is_binary(response) ->
          conn
          |> put_resp_content_type("application/json")
          |> maybe_add_session_header(session_header, session_id)
          |> send_resp(200, response)

        {:ok, nil} ->
          conn
          |> put_resp_content_type("application/json")
          |> maybe_add_session_header(session_header, session_id)
          |> send_resp(200, "{}")

        {:error, error} ->
          handle_request_error(conn, error, message)
      end
    catch
      :exit, reason ->
        Logging.transport_event("session_call_failed", %{reason: reason}, level: :error)

        send_jsonrpc_error(
          conn,
          Error.protocol(:internal_error, %{message: "Server unavailable"}),
          extract_request_id(message)
        )
    end

    defp handle_sse_request(conn, session_pid, message, session_id, context, opts) do
      reply = fn conn, result -> sse_reply(conn, result, message, session_id, opts.session_header) end

      if message["method"] == "tools/call" do
        conn = put_resp_header(conn, opts.session_header, session_id)
        stream = :erlang.alias()

        try do
          ResponseStream.serve(conn, session_pid, message, Map.put(context, :response_stream, stream), opts, reply)
        after
          :erlang.unalias(stream)
        end
      else
        reply.(conn, Session.dispatch_request(session_pid, message, context, timeout: opts.timeout))
      end
    catch
      :exit, reason ->
        Logging.transport_event("session_call_failed", %{reason: reason}, level: :error)

        send_jsonrpc_error(
          conn,
          Error.protocol(:internal_error, %{message: "Server unavailable"}),
          extract_request_id(message)
        )
    end

    defp sse_reply(conn, result, message, session_id, session_header) do
      case result do
        {:ok, response} when is_binary(response) ->
          stream_response_on_conn(conn, response, session_id, session_header)

        {:ok, nil} ->
          conn
          |> put_resp_content_type("application/json")
          |> maybe_add_session_header(session_header, session_id)
          |> send_resp(200, "{}")

        {:error, error} ->
          handle_request_error(conn, error, message)
      end
    end

    # Per MCP 2025-06-18 Streamable HTTP: a POST that opts into SSE response
    # gets its OWN stream on its OWN HTTP connection, scoped to that request.
    # Stream the response chunk on this conn and let Plug finalize the chunked
    # response. Never reuse the session-wide SSE handler (GET stream).
    defp stream_response_on_conn(conn, response, session_id, session_header) do
      conn = put_resp_header(conn, session_header, session_id)
      conn = Streaming.prepare_connection(conn)

      case Streaming.send_event(conn, response, nil) do
        {:ok, conn} ->
          conn

        {:error, reason} ->
          Logging.transport_event(
            "sse_post_send_failed",
            %{session_id: session_id, reason: inspect(reason)},
            level: :warning
          )

          conn
      end
    end

    defp handle_delete(conn, %{transport: transport, session_header: session_header} = opts) do
      case get_req_header(conn, session_header) do
        [session_id] when is_binary(session_id) and session_id != "" ->
          StreamableHTTP.unregister_sse_handler(transport, session_id)

          case StreamableHTTP.close_session_stream(transport, session_id) do
            :ok ->
              delete_session_from_store(opts, session_id)
              stop_session_process(opts, session_id)

              conn
              |> put_resp_content_type("application/json")
              |> send_resp(200, "{}")

            {:error, reason} ->
              Logging.transport_event(
                "session_stream_delete_failed",
                %{session_id: session_id, reason: inspect(reason)},
                level: :error
              )

              send_error(conn, 500, "Failed to delete session stream")
          end

        _ ->
          send_error(conn, 400, "Session ID required")
      end
    end

    # Session management

    defp find_session(%{registry_mod: mod, registry_name: name}, session_id) do
      mod.lookup_session(name, session_id)
    end

    # Notifications and responses arrive on a session that already exists, but in
    # a multi-instance (horizontally scaled) deployment the request may be routed
    # to a node whose local registry has never seen it. A session persisted to
    # the configured `Session.Store` on one node is restored on another instead
    # of 404ing. When the store cannot restore it (or none is configured), the
    # client gets a 404 so it knows to re-`initialize` — the session is gone and
    # silently auto-initializing an empty one would hide that.
    defp find_or_restore_session(opts, session_id, _context) do
      case find_session(opts, session_id) do
        {:ok, pid} ->
          {:ok, pid}

        {:error, :not_found} ->
          case restore_session_from_store(opts, session_id) do
            {:ok, _} = ok -> ok
            {:error, _} -> {:error, :not_found}
          end
      end
    end

    defp find_or_create_session(opts, session_id, message, _context) do
      case find_session(opts, session_id) do
        {:ok, pid} ->
          {:ok, pid}

        {:error, :not_found} when Message.is_initialize(message) ->
          start_new_session(opts, session_id)

        {:error, :not_found} ->
          case restore_session_from_store(opts, session_id) do
            {:ok, _} = ok -> ok
            {:error, _} -> {:error, :not_found}
          end
      end
    end

    defp start_new_session(
           %{server: server, registry_mod: registry_mod, registry_name: registry_name} = opts,
           session_id,
           extra_opts \\ []
         ) do
      session_config = ServerSupervisor.get_session_config(server)
      session_name = Registry.resolve_session_name(registry_mod, registry_name, session_id)

      session_opts =
        [
          session_id: session_id,
          server_module: server,
          name: session_name,
          transport: session_config.transport,
          session_idle_timeout: session_config.session_idle_timeout || 1_800_000,
          timeout: opts.timeout,
          task_supervisor: session_config.task_supervisor,
          task_store: Map.get(session_config, :task_store),
          session_store: Map.get(session_config, :session_store)
        ] ++ extra_opts

      case ServerSupervisor.start_session(server, session_opts) do
        {:ok, pid} ->
          registry_mod.register_session(registry_name, session_id, pid)
          {:ok, pid}

        {:error, {:already_started, pid}} ->
          {:ok, pid}

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp restore_session_from_store(%{server: server} = opts, session_id) do
      case session_store_adapter(server) do
        nil ->
          {:error, :no_session}

        store ->
          case store.load(session_id, []) do
            {:ok, stored_state} ->
              pre_initialized = stored_state["initialized"] == true
              start_new_session(opts, session_id, pre_initialized: pre_initialized)

            _ ->
              {:error, :no_session}
          end
      end
    end

    # Helper functions

    defp normalize_allowed_origins!(origins) when is_list(origins) do
      Enum.map(origins, &normalize_allowed_origin!/1)
    end

    defp normalize_allowed_origins!(origin) when is_binary(origin) or origin in [:same_origin, :loopback] do
      [normalize_allowed_origin!(origin)]
    end

    defp normalize_allowed_origins!(origins) do
      raise ArgumentError,
            "invalid :allowed_origins #{inspect(origins)}; expected a list of origins or :same_origin/:loopback"
    end

    defp normalize_allowed_origin!(:same_origin), do: :same_origin
    defp normalize_allowed_origin!(:loopback), do: :loopback

    defp normalize_allowed_origin!(origin) when is_binary(origin) do
      case parse_origin(origin) do
        {:ok, parsed_origin} ->
          parsed_origin

        :error ->
          raise ArgumentError,
                "invalid :allowed_origins entry #{inspect(origin)}; expected a serialized HTTP origin"
      end
    end

    defp normalize_allowed_origin!(origin) do
      raise ArgumentError,
            "invalid :allowed_origins entry #{inspect(origin)}; expected a serialized HTTP origin, :same_origin, or :loopback"
    end

    defp origin_allowed?(conn, allowed_origins) do
      case get_req_header(conn, "origin") do
        [] ->
          true

        [origin] ->
          case parse_origin(origin) do
            {:ok, parsed_origin} ->
              Enum.any?(allowed_origins, &allowed_origin?(&1, parsed_origin, conn))

            :error ->
              false
          end

        _multiple ->
          false
      end
    end

    defp allowed_origin?(:same_origin, origin, conn), do: same_origin?(origin, conn)
    defp allowed_origin?(:loopback, origin, _conn), do: loopback_origin?(origin)
    defp allowed_origin?(allowed_origin, origin, _conn), do: allowed_origin == origin

    defp parse_origin(origin) when is_binary(origin) do
      with true <- origin != "" and String.trim(origin) == origin,
           {:ok, %URI{} = uri} <- URI.new(origin),
           {:ok, scheme} <- origin_scheme(uri.scheme),
           {:ok, host} <- normalize_origin_host(uri.host),
           true <- is_nil(uri.userinfo) and is_nil(uri.path) and is_nil(uri.query) and is_nil(uri.fragment),
           {:ok, port} <- origin_port(scheme, uri.port) do
        {:ok, {scheme, host, port}}
      else
        _ -> :error
      end
    end

    defp parse_origin(_origin), do: :error

    defp origin_scheme(scheme) when is_binary(scheme) do
      case String.downcase(scheme) do
        scheme when scheme in ["http", "https"] -> {:ok, scheme}
        _ -> :error
      end
    end

    defp origin_scheme(_scheme), do: :error

    defp origin_port("http", nil), do: {:ok, 80}
    defp origin_port("https", nil), do: {:ok, 443}
    defp origin_port(_scheme, port) when is_integer(port) and port in 1..65_535, do: {:ok, port}
    defp origin_port(_scheme, _port), do: :error

    defp normalize_origin_host(host) when is_binary(host) do
      case :inet.parse_address(String.to_charlist(strip_brackets(host))) do
        {:ok, address} ->
          {:ok, {:ip, address}}

        {:error, _reason} ->
          if Regex.match?(~r/\A[a-z0-9._~-]+\z/i, host) do
            {:ok, {:name, String.downcase(host)}}
          else
            :error
          end
      end
    end

    defp normalize_origin_host(_host), do: :error

    defp strip_brackets(host) do
      case host do
        "[" <> rest ->
          if String.ends_with?(rest, "]"), do: String.slice(rest, 0..-2//1), else: host

        _ ->
          host
      end
    end

    defp same_origin?({scheme, host, port}, conn) do
      request_scheme = conn.scheme |> to_string() |> String.downcase()

      case normalize_origin_host(to_string(conn.host)) do
        {:ok, request_host} ->
          request_scheme == scheme and
            request_host == host and
            effective_port(request_scheme, conn.port) == port

        :error ->
          false
      end
    end

    defp loopback_origin?({scheme, {:name, "localhost"}, _port}) when scheme in ["http", "https"], do: true

    defp loopback_origin?({scheme, {:ip, {127, _, _, _}}, _port}) when scheme in ["http", "https"], do: true

    defp loopback_origin?({scheme, {:ip, {0, 0, 0, 0, 0, 0, 0, 1}}, _port}) when scheme in ["http", "https"] do
      true
    end

    defp loopback_origin?(_origin), do: false

    defp effective_port("http", nil), do: 80
    defp effective_port("https", nil), do: 443
    defp effective_port(_scheme, port), do: port

    defp reject_origin(conn) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(403, JSON.encode!(%{"error" => "forbidden"}))
      |> halt()
    end

    defp session_store_adapter(server) do
      case ServerSupervisor.get_session_config(server) do
        %{session_store: {store, _opts}} -> store
        _ -> nil
      end
    end

    defp wants_sse?(conn) do
      conn
      |> get_req_header("accept")
      |> List.first("")
      |> String.contains?("text/event-stream")
    end

    defp validate_accept_header(conn) do
      accept_header =
        conn
        |> get_req_header("accept")
        |> List.first("")

      if String.contains?(accept_header, "application/json") do
        :ok
      else
        {:error, :invalid_accept_header}
      end
    end

    defp get_or_create_session_id(conn, session_header) do
      case get_req_header(conn, session_header) do
        [session_id] when is_binary(session_id) and session_id != "" ->
          session_id

        _ ->
          ID.generate_session_id()
      end
    end

    defp determine_session_id(conn, session_header, message) when Message.is_initialize(message) do
      case get_req_header(conn, session_header) do
        [session_id] when is_binary(session_id) and session_id != "" ->
          session_id

        _ ->
          ID.generate_session_id()
      end
    end

    defp determine_session_id(conn, session_header, _message) do
      get_or_create_session_id(conn, session_header)
    end

    defp maybe_parse_messages(body, server) when is_binary(body) do
      case Message.decode(body, extension_methods: Handlers.extension_methods(server)) do
        {:ok, messages} ->
          {:ok, messages}

        {:error, reason} ->
          Logging.transport_event(
            "parse_error",
            %{body_size: byte_size(body), reason: inspect(reason)},
            level: :error
          )

          {:error, reason}
      end
    end

    defp maybe_parse_messages(body, server) when is_map(body) do
      case Message.validate_message(body, extension_methods: Handlers.extension_methods(server)) do
        {:ok, message} -> {:ok, [message]}
        {:error, reason} -> {:error, reason}
      end
    end

    defp maybe_add_session_header(conn, session_header, session_id) do
      if get_req_header(conn, session_header) == [] do
        put_resp_header(conn, session_header, session_id)
      else
        conn
      end
    end

    defp maybe_read_request_body(%{body_params: %Unfetched{aspect: :body_params}} = conn, %{timeout: timeout}) do
      case Plug.Conn.read_body(conn, read_timeout: timeout) do
        {:ok, body, conn} -> {:ok, body, conn}
        {:error, reason} -> {:error, reason}
      end
    end

    defp maybe_read_request_body(%{body_params: body} = conn, _), do: {:ok, body, conn}

    defp send_error(conn, status, message) do
      data = %{data: %{message: message, http_status: status}}

      mcp_error =
        case status do
          404 -> Error.protocol(:invalid_request, data)
          405 -> Error.protocol(:method_not_found, data)
          406 -> Error.protocol(:invalid_request, data)
          _ -> Error.protocol(:internal_error, data)
        end

      {:ok, error_response} = Error.to_json_rpc(mcp_error, ID.generate_error_id())

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, error_response)
    end

    defp send_jsonrpc_error(conn, %Error{} = error, id) do
      error_id = id || ID.generate_error_id()
      {:ok, encoded_error} = Error.to_json_rpc(error, error_id)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, encoded_error)
    end

    defp handle_request_error(conn, %Error{} = error, body) do
      send_jsonrpc_error(conn, error, extract_request_id(body))
    end

    defp handle_request_error(conn, reason, body) do
      Logging.transport_event("request_error", %{reason: reason}, level: :error)

      send_jsonrpc_error(
        conn,
        Error.wrap_reason(reason),
        extract_request_id(body)
      )
    end

    defp extract_request_id(%{"id" => request_id}), do: request_id
    defp extract_request_id(_), do: nil

    defp extract_request_id_from_body(%{"id" => request_id}), do: request_id

    defp extract_request_id_from_body(body) when is_binary(body) do
      case JSON.decode(body) do
        {:ok, %{"id" => request_id}} -> request_id
        _ -> nil
      end
    end

    defp extract_request_id_from_body(_), do: nil

    defp build_request_context(conn, auth_claims) do
      %{
        assigns: conn.assigns,
        type: :http,
        req_headers: conn.req_headers,
        query_params: fetch_query_params_safe(conn),
        remote_ip: conn.remote_ip,
        scheme: conn.scheme,
        host: conn.host,
        port: conn.port,
        request_path: conn.request_path,
        auth: auth_claims
      }
    end

    defp handle_well_known(conn, %{authorization: nil}) do
      send_error(conn, 404, "Not found")
    end

    defp handle_well_known(conn, %{authorization: auth_config}) do
      metadata = Authorization.build_resource_metadata(auth_config)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, JSON.encode!(metadata))
    end

    defp authorize(conn, %{authorization: nil}), do: {:ok, conn, nil}

    defp authorize(conn, %{authorization: auth_config}) do
      Telemetry.span_authorization(%{validator: validator_module(auth_config)}, fn ->
        authorize_bearer(conn, auth_config)
      end)
    end

    # Runs the bearer authorization flow, pairing the `authorize/2` result with
    # the bounded outcome for the telemetry span. Expected failures halt the
    # connection with a 401; they never raise.
    defp authorize_bearer(conn, auth_config) do
      case extract_bearer_token(conn) do
        {:ok, token} ->
          validate_bearer_token(conn, token, auth_config)

        {:error, reason} ->
          {{:halt, unauthorized_response(conn, auth_config)}, Authorization.outcome(reason)}
      end
    end

    defp validate_bearer_token(conn, token, auth_config) do
      {validator_mod, validator_opts} = auth_config.validator
      _ = validator_opts

      # Deprecated single-shot event; superseded by the authorization span.
      Telemetry.execute(
        Telemetry.event_server_authorization_validate(),
        %{system_time: System.system_time()},
        %{validator: validator_mod}
      )

      case validator_mod.validate_token(token, auth_config) do
        {:ok, raw_claims} ->
          claims = Authorization.normalize_claims(raw_claims)

          with :ok <- Authorization.validate_expiry(claims),
               :ok <- Authorization.validate_audience(claims, auth_config) do
            {{:ok, conn, claims}, :ok}
          else
            {:error, reason} ->
              {{:halt, unauthorized_response(conn, auth_config)}, Authorization.outcome(reason)}
          end

        {:error, reason} ->
          {{:halt, unauthorized_response(conn, auth_config)}, Authorization.outcome(reason)}
      end
    end

    defp validator_module(%{validator: {validator_mod, _opts}}), do: validator_mod

    defp unauthorized_response(conn, auth_config) do
      www_auth = Authorization.build_www_authenticate(auth_config, :unauthorized)

      conn
      |> put_resp_header("www-authenticate", www_auth)
      |> put_resp_content_type("application/json")
      |> send_resp(401, JSON.encode!(%{"error" => "unauthorized"}))
      |> halt()
    end

    defp extract_bearer_token(conn) do
      conn
      |> get_req_header("authorization")
      |> List.first()
      |> parse_bearer_header()
    end

    defp parse_bearer_header(header) when is_binary(header) do
      case String.split(header, ~r/\s+/, parts: 2) do
        [scheme, token] ->
          if String.downcase(scheme) == "bearer" and token != "" do
            {:ok, String.trim(token)}
          else
            {:error, :missing_token}
          end

        _ ->
          {:error, :missing_token}
      end
    end

    defp parse_bearer_header(_), do: {:error, :missing_token}

    defp fetch_query_params_safe(conn) do
      case conn.query_params do
        %Unfetched{} -> nil
        params -> params
      end
    end

    defp start_sse_streaming(conn, params) do
      %{transport: transport, session_id: session_id, session_header: session_header} = params
      handler_pid = self()

      conn
      |> put_resp_header(session_header, session_id)
      |> Streaming.prepare_connection()
      |> Streaming.start(transport, session_id,
        event_store: params.event_store,
        keepalive_interval: params.keepalive_interval,
        resume_from: Map.get(params, :resume_from),
        retry: params.retry,
        on_close: fn ->
          StreamableHTTP.unregister_sse_handler(transport, session_id, handler_pid)
        end
      )
    end

    defp delete_session_from_store(%{server: server}, session_id) do
      case ServerSupervisor.get_session_config(server) do
        %{session_store: {store, _opts}} -> store.delete(session_id, [])
        _ -> :ok
      end
    end

    defp stop_session_process(%{server: server, registry_mod: registry_mod}, session_id) do
      ServerSupervisor.stop_session(server, registry_mod, session_id)
    end
  end
end
