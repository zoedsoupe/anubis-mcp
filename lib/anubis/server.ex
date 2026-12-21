defmodule Anubis.Server do
  @moduledoc """
  Build MCP servers that extend language model capabilities.

  MCP servers are specialized processes that provide three core primitives to AI assistants:
  **Resources** (contextual data like files or schemas), **Tools** (actions the model can invoke),
  and **Prompts** (user-selectable templates). They operate in a secure, isolated architecture
  where clients maintain 1:1 connections with servers, enabling composable functionality while
  maintaining strict security boundaries.

  ## Quick Start

  Create a server in three steps:

      defmodule MyServer do
        use Anubis.Server,
          name: "my-server",
          version: "1.0.0",
          capabilities: [:tools]

        component MyServer.Calculator
      end

      defmodule MyServer.Calculator do
        @moduledoc "Add two numbers"

        use Anubis.Server.Component, type: :tool

        schema do
          field :a, :number, required: true
          field :b, :number, required: true
        end

        def execute(%{a: a, b: b}, _frame) do
          {:ok, a + b}
        end
      end

      # In your supervision tree
      children = [{MyServer, transport: :stdio}]
      Supervisor.start_link(children, strategy: :one_for_one)

  Your server is now a living process that AI assistants can connect to, discover available
  tools, and execute calculations through a secure protocol boundary.

  ## Capabilities

  Declare what your server can do:

  - **`:tools`** - Execute functions with structured inputs and outputs
  - **`:resources`** - Provide data that models can read (files, APIs, databases)
  - **`:prompts`** - Offer reusable templates for common interactions
  - **`:logging`** - Allow clients to configure verbosity levels

  Configure capabilities with options:

      use Anubis.Server,
        capabilities: [
          :tools,
          {:resources, subscribe?: true},      # Enable resource update subscriptions
          {:prompts, list_changed?: true}      # Notify when prompts change
        ]

  Extensions are declared by identifier with their settings map. They are
  advertised from protocol revision 2026-07-28, which added `extensions` to
  the server capabilities:

      use Anubis.Server,
        capabilities: [:tools, extensions: %{"io.modelcontextprotocol/ui" => %{}}]

  ## Extension methods

  An extension may define JSON-RPC methods of its own, such as `skills/list`
  and `skills/get` in the Skills extension. Transports reject any method the
  negotiated protocol version does not model with `-32601`, so declare the
  methods a server implements with `:extension_methods`, and answer them in
  `c:handle_request/2`:

      use Anubis.Server,
        name: "skills-server",
        version: "1.0.0",
        capabilities: [extensions: %{"io.modelcontextprotocol/skills" => %{}}],
        extension_methods: ["skills/list", "skills/get"]

      @impl true
      def handle_request(%{"method" => "skills/list"}, frame) do
        {:reply, %{"skills" => []}, frame}
      end

  A declared method passes transport validation in both protocol eras and
  reaches `c:handle_request/2` with the same frame, authorization and assigns
  as any other request. Over stateless HTTP the request still needs a matching
  `Mcp-Method` header and the request `_meta`, and its result gets the
  `resultType` every stateless result carries. Its `params` are not validated
  against a schema, so check them in the handler. A method the protocol already
  defines cannot be declared, nor can one starting with `rpc.`, which JSON-RPC
  reserves. Declaring a method does not advertise it: advertise the extension
  under `capabilities`. Neither declaring nor advertising negotiates support
  with the peer, so a handler or the host stays responsible for the fallback
  or the rejection when the peer does not support the extension. Requests your clauses do not
  match, standard methods included, fall through to the default routing, which
  answers a declared method it does not know with `-32601`.

  ## Components

  Register tools, resources, and prompts as components:

      component MyServer.FileReader           # Auto-named as "file_reader"
      component MyServer.ApiClient, name: "api"   # Custom name

  Components are modules that implement specific behaviors
  and are automatically discovered by clients through the protocol.

  ## Server Lifecycle

  Your server follows a predictable lifecycle with callbacks you can hook into:

  1. **`init/2`** - Set up initial state when the server starts
  2. **`handle_request/2`** - Process MCP protocol requests from clients
  3. **`handle_notification/2`** - React to one-way client messages
  4. **`handle_info/2`** - Bridge external events into MCP notifications

  Most protocol handling is automatic - you typically only implement `init/2` for setup
  and occasionally override other callbacks for custom behavior.

  ## Sending Notifications

  Notification functions deliver to the Session serving the caller, so they work
  from any callback: the Session's own (`init/2`, `handle_info/2`, ...) and the
  request handlers of tools, prompts and resources, which run in a task the
  Session starts. From any other process, use `send/2` with the session PID.

      # Inside a callback:
      def handle_info(:data_changed, frame) do
        Anubis.Server.send_tools_list_changed()
        {:noreply, frame}
      end
  """

  alias Anubis.MCP.ElicitationSchema
  alias Anubis.Server.Component
  alias Anubis.Server.Component.Icons
  alias Anubis.Server.Component.Prompt
  alias Anubis.Server.Component.Resource
  alias Anubis.Server.Component.Tool
  alias Anubis.Server.ConfigurationError
  alias Anubis.Server.Frame
  alias Anubis.Server.Handlers
  alias Anubis.Server.Response

  @server_capabilities ~w(prompts tools resources logging completion)a
  @protocol_versions Anubis.Protocol.Registry.supported_versions()

  @type request :: map()
  @type response :: map()
  @type notification :: map()
  @type mcp_error :: Anubis.MCP.Error.t()
  @type server_info :: map()
  @type server_capabilities :: map()

  @doc """
  Called after a client requests a `initialize` request.

  This callback is invoked while the MCP handshake starts and so the client may not sent
  the `notifications/initialized` message yet. For checking if the notification was already sent
  and the MCP handshake was successfully completed, you can check the `context.initialized` field
  in the frame.

  It receives the client's information and
  the current frame, allowing you to perform client-specific setup, validate capabilities,
  or prepare resources based on the connected client.

  Returning `{:error, reason}` rejects the session: the transport answers the
  request with an encodable JSON-RPC error. Return an `Anubis.MCP.Error` struct
  to control the error code sent to the client; any other term is wrapped as an
  internal error with a stringified message.

  Requests of the stateless era (2026-07-28 onward) have no handshake. Over
  Streamable HTTP each one is served by a session of its own, and `init/2` runs
  for every such request, with the client info that request carries, before
  it is handled; `clientInfo` is optional in that era, and a request without
  it passes an empty map. The frame it returns lives only as long as the request.
  """
  @callback init(client_info :: map(), Frame.t()) :: {:ok, Frame.t()} | {:error, term()}

  @doc """
  Handles a tool call request.

  This callback is invoked when a client calls a specific tool. It receives the tool name,
  the arguments provided by the client, and the current frame.
  """
  @callback handle_tool_call(name :: String.t(), arguments :: map(), Frame.t()) ::
              {:reply, result :: term(), Frame.t()}
              | {:error, mcp_error(), Frame.t()}

  @doc """
  Handles a resource read request.
  """
  @callback handle_resource_read(uri :: String.t(), Frame.t()) ::
              {:reply, content :: map(), Frame.t()}
              | {:error, mcp_error(), Frame.t()}

  @doc """
  Handles a prompt get request.
  """
  @callback handle_prompt_get(name :: String.t(), arguments :: map(), Frame.t()) ::
              {:reply, messages :: list(), Frame.t()}
              | {:error, mcp_error(), Frame.t()}

  @doc """
  Low-level handler for any MCP request.

  When implemented, it bypasses automatic routing to specific handlers.
  Return `{:reply, response, frame}` to answer, `{:error, error, frame}` to
  report a failure, or `{:noreply, frame}` to complete without a response body.
  A no-reply completion is not deferred work: stateless HTTP returns 202 if
  headers have not been sent, or closes an open SSE response without a final
  event.
  """
  @callback handle_request(request :: request(), state :: Frame.t()) ::
              {:reply, response :: response(), new_state :: Frame.t()}
              | {:noreply, new_state :: Frame.t()}
              | {:error, error :: mcp_error(), new_state :: Frame.t()}

  @doc """
  Handles incoming MCP notifications from clients.
  """
  @callback handle_notification(notification :: notification(), state :: Frame.t()) ::
              {:noreply, new_state :: Frame.t()}
              | {:error, error :: mcp_error(), new_state :: Frame.t()}

  @callback server_info :: server_info()
  @callback server_capabilities :: server_capabilities()
  @doc """
  Returns the protocol versions served by this server.

  Defaults to all registered versions, including the stateless era. Set the
  `:protocol_versions` use option or implement this callback to restrict them.
  The `initialize` handshake only negotiates legacy versions.
  """
  @callback supported_protocol_versions() :: [String.t()]

  @doc """
  Returns the extension request methods this server answers in `c:handle_request/2`.

  Defaults to the `:extension_methods` use option, or `[]`. Transports admit a
  request for one of these methods instead of rejecting it with `-32601`; see
  "Extension methods" in the module documentation. Admission does not check
  that the peer supports the extension: the handler decides what to do when it
  does not.
  """
  @callback extension_methods() :: [String.t()]

  @doc """
  Returns optional instructions describing how to use the server and its features.

  This can be used by clients to improve the LLM's understanding of available tools,
  resources, etc. It can be thought of like a "hint" to the model. For example, this
  information MAY be added to the system prompt.

  Return `nil` to omit the instructions field from the initialize response.
  """
  @callback server_instructions() :: String.t() | nil

  @doc """
  Returns the instructions for *this* connection, given the frame the handshake will answer with.

  Optional, and takes precedence over `c:server_instructions/0` when defined. The frame carries
  the transport's assigns — whatever a `Plug` put on the connection before the request reached
  the server — so a server whose guidance depends on who is asking can vary it here.

  `c:init/2` cannot serve this purpose: it runs when the client acknowledges the handshake,
  after the `initialize` result carrying the instructions has already been sent.

  ## Examples

      @impl Anubis.Server
      def server_instructions(frame) do
        case frame.assigns[:plan] do
          :enterprise -> "You may call `bulk_export`. Confirm the range before exporting."
          _ -> "Exports run one record at a time."
        end
      end

  Return `nil` to omit the field from the `initialize` result.
  """
  @callback server_instructions(frame :: Frame.t()) :: String.t() | nil

  @doc """
  Returns the tools *this* connection may list and call, given its frame.

  Optional. It is applied to the compile-time components concatenated with the frame's runtime
  tools, every time the list is built — which is both `tools/list` and the lookup `tools/call`
  does, so a tool withheld here cannot be reached by name either.

  The frame carries the transport's assigns, so a server whose surface depends on who is asking
  resolves it here rather than at registration. `c:init/2` cannot serve this purpose: it runs
  once per session, and on a session restored from a store it runs before the request's assigns
  are attached.

  Return the tools unchanged to serve everyone the same surface. A tool may also be returned
  *rewritten* — a description or a schema that names something one caller may not be shown is a
  connection-level decision, and the struct is the place to make it.

  ## Examples

      @impl Anubis.Server
      def server_tools(tools, frame) do
        if frame.assigns[:plan] == :enterprise do
          tools
        else
          Enum.reject(tools, &(&1.name == "bulk_export"))
        end
      end

  """
  @callback server_tools(tools :: [Tool.t()], frame :: Frame.t()) :: [Tool.t()]

  @doc """
  Returns the caching hints for a cacheable stateless-era result.

  Revision 2026-07-28 requires `ttlMs` and `cacheScope` on the complete results
  of `server/discover`, `tools/list`, `prompts/list`, `resources/list`,
  `resources/templates/list` and `resources/read`. Optional; without it every
  such result says `ttl_ms: 0` (stale at once) and `scope: :private`.

  `:public` means the result is the same for every caller, so a shared cache
  may serve it to anyone; answer `:private` for anything that varies with the
  caller, such as a tool list filtered per user. A handler that puts `"ttlMs"`
  or `"cacheScope"` in its own result keeps them. Results of a multi
  round-trip retry, which carry client input, always say `ttl_ms: 0`.

  ## Examples

      @impl Anubis.Server
      def cache_hints("tools/list"), do: %{ttl_ms: to_timeout(minute: 5), scope: :private}
      def cache_hints(_method), do: %{ttl_ms: 0, scope: :private}
  """
  @callback cache_hints(method :: String.t()) :: %{ttl_ms: non_neg_integer(), scope: :public | :private}

  @doc """
  Called when a session is being auto-recovered after expiry.

  Invoked during `auto_initialize/1` instead of the normal client handshake.
  Receives the session ID and the current frame (pre-populated from the session
  store if one is configured).

  Return values:
  - `{:ok, frame}` — accept recovery using synthetic client info
  - `{:ok, client_info, frame}` — accept recovery and supply real client info
  - `{:error, reason}` — reject recovery; the client receives an internal error

  If this callback is not implemented, the default behavior is unchanged:
  synthetic client info is used and `init/2` is called normally.
  """
  @callback handle_session_expired(session_id :: String.t(), Frame.t()) ::
              {:ok, Frame.t()}
              | {:ok, client_info :: map(), Frame.t()}
              | {:error, reason :: term()}

  @callback handle_info(event :: term, Frame.t()) ::
              {:noreply, Frame.t()}
              | {:noreply, Frame.t(), timeout() | :hibernate | {:continue, arg :: term}}
              | {:stop, reason :: term, Frame.t()}

  @callback handle_call(request :: term, from :: GenServer.from(), Frame.t()) ::
              {:reply, reply :: term, Frame.t()}
              | {:reply, reply :: term, Frame.t(), timeout() | :hibernate | {:continue, arg :: term}}
              | {:noreply, Frame.t()}
              | {:noreply, Frame.t(), timeout() | :hibernate | {:continue, arg :: term}}
              | {:stop, reason :: term, reply :: term, Frame.t()}
              | {:stop, reason :: term, Frame.t()}

  @callback handle_cast(request :: term, Frame.t()) ::
              {:noreply, Frame.t()}
              | {:noreply, Frame.t(), timeout() | :hibernate | {:continue, arg :: term}}
              | {:stop, reason :: term, Frame.t()}

  @callback terminate(reason :: term, Frame.t()) :: term

  @doc """
  Invoked when a client responds to a `sampling/createMessage` request.

  From MCP 2025-11-25 on, the result content may include `tool_use` blocks.
  The server executes them and continues the conversation by sending a user
  message that contains only matching `tool_result` blocks.
  """
  @callback handle_sampling(
              response :: map(),
              request_id :: String.t(),
              Frame.t()
            ) ::
              {:noreply, Frame.t()}
              | {:stop, reason :: term(), Frame.t()}

  @callback handle_completion(ref :: String.t(), argument :: map(), Frame.t()) ::
              {:reply, Response.t() | map(), Frame.t()}
              | {:error, mcp_error(), Frame.t()}

  @callback handle_roots(
              roots :: list(map()),
              request_id :: String.t(),
              Frame.t()
            ) ::
              {:noreply, Frame.t()}
              | {:stop, reason :: term(), Frame.t()}

  @callback handle_elicitation(
              response :: map(),
              request_id :: String.t(),
              Frame.t()
            ) ::
              {:noreply, Frame.t()}
              | {:stop, reason :: term(), Frame.t()}

  @doc """
  Transforms `frame.assigns` into a JSON-safe map before session persistence.

  `frame.assigns` is copied verbatim into the session store. Runtime values that
  are not JSON-encodable (Ecto structs, `MapSet`, PIDs, functions, etc.) make
  persistence fail. Implement this callback to project assigns down to the
  JSON-safe subset you actually need persisted (e.g. `%{"user_id" => id}`),
  avoiding storing full domain structs or PII.

  On recovery, the restored frame is handed back to `handle_session_expired/2`,
  where the host rehydrates runtime state from these persisted values.

  Defaults to the identity function when not implemented.
  """
  @callback serialize_assigns(assigns :: map()) :: map()

  @doc """
  Names of session tools safe to run alongside other requests. Defaults to none.

  Each receives a snapshot of the session frame. Changes to the returned frame
  are discarded. Only opt in handlers whose side effects are concurrency-safe.
  At most 16 such calls run per session. Task-augmented and stateless calls
  retain their own execution model.
  """
  @callback concurrent_tools() :: [String.t()]

  @optional_callbacks concurrent_tools: 0,
                      server_instructions: 1,
                      server_tools: 2,
                      handle_notification: 2,
                      handle_info: 2,
                      handle_call: 3,
                      handle_cast: 2,
                      terminate: 2,
                      handle_tool_call: 3,
                      handle_resource_read: 2,
                      handle_prompt_get: 3,
                      handle_request: 2,
                      init: 2,
                      handle_sampling: 3,
                      handle_completion: 3,
                      handle_roots: 3,
                      handle_elicitation: 3,
                      server_instructions: 0,
                      cache_hints: 1,
                      extension_methods: 0,
                      handle_session_expired: 2,
                      serialize_assigns: 1

  @doc false
  defguard is_server_capability(capability) when capability in @server_capabilities

  @doc false
  defguard is_supported_capability(capabilities, capability)
           when is_map_key(capabilities, capability)

  @doc false
  defmacro __using__(opts) do
    quote generated: true do
      @behaviour Anubis.Server

      import Anubis.Server
      import Anubis.Server.Component, only: [field: 3]
      import Anubis.Server.Frame

      require Anubis.MCP.Message

      Module.register_attribute(__MODULE__, :components, accumulate: true)
      Module.register_attribute(__MODULE__, :anubis_server_opts, persist: true)
      Module.put_attribute(__MODULE__, :anubis_server_opts, unquote(opts))

      @before_compile Anubis.Server
      @after_compile Anubis.Server

      @__authorization_config__ unquote(Keyword.get(opts, :authorization))

      def __authorization__, do: @__authorization_config__

      def child_spec(opts) do
        auth_config = @__authorization_config__

        opts =
          if auth_config && not Keyword.has_key?(opts, :authorization) do
            Keyword.put(opts, :authorization, auth_config)
          else
            opts
          end

        %{
          id: __MODULE__,
          start: {Anubis.Server.Supervisor, :start_link, [__MODULE__, opts]},
          type: :supervisor,
          restart: :permanent
        }
      end

      defoverridable child_spec: 1
    end
  end

  @doc """
  Registers a component (tool, prompt, or resource) with the server.
  """
  defmacro component(module, opts \\ []) do
    quote bind_quoted: [module: module, opts: opts] do
      @components {module, opts}
    end
  end

  @doc false
  def __derive_component_name__(module) do
    defined? = Anubis.exported?(module, :name, 0)
    name = if defined?, do: module.name()

    if is_nil(name) do
      module
      |> Module.split()
      |> List.last()
      |> Macro.underscore()
    else
      name
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    components = Module.get_attribute(env.module, :components, [])
    opts = get_server_opts(env.module)

    quote generated: true do
      def __components__, do: Anubis.Server.parse_components(unquote(Macro.escape(components)))
      def __components__(:tool), do: Enum.filter(__components__(), &match?(%Tool{}, &1))
      def __components__(:prompt), do: Enum.filter(__components__(), &match?(%Prompt{}, &1))
      def __components__(:resource), do: Enum.filter(__components__(), &match?(%Resource{}, &1))

      @impl Anubis.Server
      def handle_request(%{} = request, frame) do
        Handlers.handle(request, __MODULE__, frame)
      end

      unquote(maybe_define_server_info(env.module, opts[:name], opts[:version], opts[:icons], opts[:website_url]))
      unquote(maybe_define_server_capabilities(env.module, opts[:capabilities]))
      unquote(maybe_define_protocol_versions(env.module, opts[:protocol_versions]))
      unquote(maybe_define_extension_methods(env.module, opts[:extension_methods]))
      unquote(maybe_define_server_instructions(env.module, opts[:instructions]))

      defoverridable handle_request: 2
    end
  end

  @doc false
  def parse_components(components) when is_list(components) do
    components
    |> Enum.flat_map(&parse_components/1)
    |> Enum.sort_by(& &1.name)
  end

  def parse_components({mod, opts}) when is_atom(mod) and is_list(opts) do
    Code.ensure_loaded(mod)

    if not function_exported?(mod, :__mcp_component_type__, 0) do
      raise ArgumentError,
            "Module #{inspect(mod)} is not a valid component. " <>
              "Use `use Anubis.Server.Component, type: :tool/:prompt/:resource`"
    end

    type = Component.get_type(mod)
    name = opts[:name] || __derive_component_name__(mod)
    parse_components({type, name, mod})
  end

  def parse_components({:tool, name, mod}) do
    annotations = if Anubis.exported?(mod, :annotations, 0), do: mod.annotations()
    icons = component_icons(mod)
    meta = if Anubis.exported?(mod, :meta, 0), do: mod.meta()
    output_schema = if Anubis.exported?(mod, :output_schema, 0), do: mod.output_schema()
    task_support = if Anubis.exported?(mod, :task_support, 0), do: mod.task_support(), else: :forbidden
    title = if Anubis.exported?(mod, :title, 0), do: mod.title(), else: name
    title = determine_tool_title(annotations, title)
    scopes = if Anubis.exported?(mod, :__scopes__, 0), do: mod.__scopes__(), else: []

    validate_output = if output_schema, do: output_validator(mod)

    if Anubis.exported?(mod, :input_schema, 0) do
      validate_input = input_validator(mod)

      [
        %Tool{
          name: name,
          title: title,
          description: Component.get_description(mod),
          input_schema: mod.input_schema(),
          output_schema: output_schema,
          annotations: annotations,
          icons: icons,
          meta: meta,
          task_support: task_support,
          handler: mod,
          validate_input: validate_input,
          validate_output: validate_output,
          scopes: scopes
        }
      ]
    else
      []
    end
  end

  def parse_components({:prompt, name, mod}) do
    title = if Anubis.exported?(mod, :title, 0), do: mod.title(), else: name
    icons = component_icons(mod)
    scopes = if Anubis.exported?(mod, :__scopes__, 0), do: mod.__scopes__(), else: []

    if Anubis.exported?(mod, :arguments, 0) do
      validate_input = input_validator(mod)

      [
        %Prompt{
          name: name,
          title: title,
          description: Component.get_description(mod),
          arguments: mod.arguments(),
          handler: mod,
          validate_input: validate_input,
          icons: icons,
          scopes: scopes
        }
      ]
    else
      []
    end
  end

  def parse_components({:resource, name, mod}) do
    title = if Anubis.exported?(mod, :title, 0), do: mod.title(), else: name
    has_uri = Anubis.exported?(mod, :uri, 0)
    has_uri_template = Anubis.exported?(mod, :uri_template, 0)
    icons = component_icons(mod)
    meta = if Anubis.exported?(mod, :meta, 0), do: mod.meta()
    scopes = if Anubis.exported?(mod, :__scopes__, 0), do: mod.__scopes__(), else: []

    cond do
      has_uri ->
        [
          %Resource{
            uri: mod.uri(),
            name: name,
            title: title,
            description: Component.get_description(mod),
            mime_type: mod.mime_type(),
            handler: mod,
            icons: icons,
            meta: meta,
            scopes: scopes
          }
        ]

      has_uri_template ->
        [
          %Resource{
            uri_template: mod.uri_template(),
            name: name,
            title: title,
            description: Component.get_description(mod),
            mime_type: mod.mime_type(),
            handler: mod,
            icons: icons,
            meta: meta,
            scopes: scopes
          }
        ]

      true ->
        []
    end
  end

  defp determine_tool_title(%{"title" => title}, _) when is_binary(title), do: title
  defp determine_tool_title(%{title: title}, _) when is_binary(title), do: title
  defp determine_tool_title(_, title) when is_binary(title), do: title

  defp component_icons(mod) do
    if Anubis.exported?(mod, :icons, 0) do
      validate_icons(mod, mod.icons())
    end
  end

  defp validate_icons(_owner, nil), do: nil

  defp validate_icons(owner, icons) do
    case Icons.icons(icons) do
      {:ok, icons} -> icons
      {:error, reason} -> raise ArgumentError, "invalid icons for #{inspect(owner)}: #{inspect(reason)}"
    end
  end

  defp input_validator(mod) do
    if Anubis.exported?(mod, :mcp_schema, 1), do: &mod.mcp_schema/1
  end

  defp output_validator(mod) do
    if Anubis.exported?(mod, :mcp_output_schema, 1), do: &mod.mcp_output_schema/1
  end

  defp get_server_opts(module) do
    case Module.get_attribute(module, :anubis_server_opts, []) do
      [opts] when is_list(opts) -> opts
      opts when is_list(opts) -> opts
      _ -> []
    end
  end

  defp maybe_define_server_info(module, name, version, icons, website_url) do
    icons = validate_icons(module, icons)

    if not Module.defines?(module, {:server_info, 0}) or is_nil(name) or
         is_nil(version) do
      info =
        %{"name" => name, "version" => version}
        |> then(&if icons, do: Map.put(&1, "icons", icons), else: &1)
        |> then(&if website_url, do: Map.put(&1, "websiteUrl", website_url), else: &1)

      quote generated: true do
        @impl Anubis.Server
        def server_info, do: unquote(Macro.escape(info))
      end
    end
  end

  defp maybe_define_server_capabilities(module, capabilities_config) do
    if not Module.defines?(module, {:server_capabilities, 0}) do
      capabilities = Enum.reduce(capabilities_config || [], %{}, &parse_capability/2)

      quote generated: true do
        @impl Anubis.Server
        def server_capabilities, do: unquote(Macro.escape(capabilities))
      end
    end
  end

  defp maybe_define_protocol_versions(module, protocol_versions) do
    if not Module.defines?(module, {:supported_protocol_versions, 0}) do
      versions = protocol_versions || @protocol_versions

      quote generated: true do
        @impl Anubis.Server
        def supported_protocol_versions, do: unquote(versions)
      end
    end
  end

  defp maybe_define_extension_methods(module, extension_methods) do
    if not Module.defines?(module, {:extension_methods, 0}) do
      methods = validate_extension_methods!(module, extension_methods || [])

      quote generated: true do
        @impl Anubis.Server
        def extension_methods, do: unquote(methods)
      end
    end
  end

  @doc false
  def validate_extension_methods!(module, methods) do
    if not (is_list(methods) and Enum.all?(methods, &(is_binary(&1) and &1 != ""))) do
      raise ArgumentError,
            "#{inspect(module)}: :extension_methods must be a list of non-empty strings, got: #{inspect(methods)}"
    end

    case Enum.filter(methods, &String.starts_with?(&1, "rpc.")) do
      [] ->
        :ok

      rpc_reserved ->
        raise ArgumentError,
              "#{inspect(module)}: :extension_methods cannot declare methods starting with the JSON-RPC reserved prefix \"rpc.\": #{inspect(rpc_reserved)}"
    end

    case Enum.filter(methods, &(&1 in protocol_methods())) do
      [] ->
        Enum.uniq(methods)

      reserved ->
        raise ArgumentError,
              "#{inspect(module)}: :extension_methods cannot declare methods the protocol defines: #{inspect(reserved)}"
    end
  end

  defp protocol_methods do
    Enum.flat_map(@protocol_versions, fn version ->
      {:ok, protocol_module} = Anubis.Protocol.Registry.get(version)
      protocol_module.request_methods() ++ protocol_module.notification_methods()
    end)
  end

  @doc false
  defp maybe_define_server_instructions(module, instructions) do
    if not Module.defines?(module, {:server_instructions, 0}) do
      quote generated: true do
        @impl Anubis.Server
        def server_instructions, do: unquote(instructions)
      end
    end
  end

  @doc false
  def parse_capability(capability, %{} = capabilities) when is_server_capability(capability) do
    Map.put(capabilities, to_string(capability), %{})
  end

  def parse_capability({:resources, opts}, %{} = capabilities) do
    subscribe? = opts[:subscribe?]
    list_changed? = opts[:list_changed?]

    resources_config =
      %{}
      |> then(&if(is_nil(subscribe?), do: &1, else: Map.put(&1, :subscribe, subscribe?)))
      |> then(&if(is_nil(list_changed?), do: &1, else: Map.put(&1, :listChanged, list_changed?)))

    Map.put(capabilities, "resources", resources_config)
  end

  def parse_capability({capability, opts}, %{} = capabilities) when is_server_capability(capability) do
    list_changed? = opts[:list_changed?]

    capability_config = if is_nil(list_changed?), do: %{}, else: %{listChanged: list_changed?}

    Map.put(capabilities, to_string(capability), capability_config)
  end

  def parse_capability({:extensions, extensions}, %{} = capabilities) when is_map(extensions) do
    Map.put(capabilities, "extensions", extensions)
  end

  def parse_capability(:tasks, %{} = capabilities) do
    parse_capability({:tasks, []}, capabilities)
  end

  def parse_capability({:tasks, opts}, %{} = capabilities) do
    Map.put(capabilities, "tasks", build_tasks_capability(opts))
  end

  defp build_tasks_capability(opts) do
    list? = Keyword.get(opts, :list?, false)
    cancel? = Keyword.get(opts, :cancel?, true)
    requests = Keyword.get(opts, :requests, tools: [:call])

    %{}
    |> maybe_put_tasks_flag("list", list?)
    |> maybe_put_tasks_flag("cancel", cancel?)
    |> Map.put("requests", build_tasks_requests(requests))
  end

  defp maybe_put_tasks_flag(map, _key, false), do: map
  defp maybe_put_tasks_flag(map, key, true), do: Map.put(map, key, %{})

  defp build_tasks_requests(requests) when is_list(requests) do
    Enum.reduce(requests, %{}, fn {category, methods}, acc ->
      Map.put(acc, to_string(category), build_tasks_request_methods(methods))
    end)
  end

  defp build_tasks_request_methods(methods) when is_list(methods) do
    Map.new(methods, fn method -> {to_string(method), %{}} end)
  end

  @doc false
  def __after_compile__(env, _bytecode) do
    module = env.module

    opts =
      case Module.get_attribute(module, :anubis_server_opts, []) do
        [opts] when is_list(opts) -> opts
        opts when is_list(opts) -> opts
        _ -> []
      end

    name = opts[:name]
    version = opts[:version]

    if not Module.defines?(env.module, {:server_info, 0}) do
      validate_server_info!(module, name, version)
    end

    # An explicit `def extension_methods` skips the `use` option validation, so
    # check what it actually returns.
    if Anubis.exported?(module, :extension_methods, 0) do
      validate_extension_methods!(module, module.extension_methods())
    end
  end

  @doc false
  def validate_server_info!(module, nil, nil) do
    raise ConfigurationError, module: module, missing_key: :both
  end

  def validate_server_info!(module, nil, _) do
    raise ConfigurationError, module: module, missing_key: :name
  end

  def validate_server_info!(module, _, nil) do
    raise ConfigurationError, module: module, missing_key: :version
  end

  def validate_server_info!(_, name, version) when is_binary(name) and is_binary(version), do: :ok

  # Notification Functions — all deliver to the Session serving the caller, see session/0

  @session_key :"$anubis_session"

  @doc false
  @spec put_session(pid()) :: term()
  def put_session(session) when is_pid(session), do: Process.put(@session_key, session)

  # Request handlers run in a task the Session starts, which records the Session
  # here; every other callback runs in the Session itself.
  defp session, do: Process.get(@session_key, self())

  @doc """
  Sends a resources list changed notification.

  **Must be called from a callback** — a Session callback or a tool, prompt or
  resource handler. From any other process the message is lost.

  For external processes, use `send(session_pid, {:send_notification, "notifications/resources/list_changed", %{}})`.
  """
  @spec send_resources_list_changed :: :ok
  def send_resources_list_changed do
    send(session(), {:send_notification, "notifications/resources/list_changed", %{}})
    :ok
  end

  @doc """
  Sends a resource updated notification for a specific resource.

  Subscription-gated: only emits if the current session has previously
  received a `resources/subscribe` request for this URI. Calls for
  unsubscribed URIs are silently dropped.

  **Must be called from a callback** — see `send_resources_list_changed/0` for details.
  """
  @spec send_resource_updated(uri :: String.t(), timestamp :: DateTime.t() | nil) :: :ok
  def send_resource_updated(uri, timestamp \\ nil) do
    params = %{"uri" => uri}
    params = if timestamp, do: Map.put(params, "timestamp", timestamp), else: params
    send(session(), {:send_resource_update, uri, params})
    :ok
  end

  @doc """
  Sends a prompts list changed notification.

  **Must be called from a callback** — see `send_resources_list_changed/0` for details.
  """
  @spec send_prompts_list_changed :: :ok
  def send_prompts_list_changed do
    send(session(), {:send_notification, "notifications/prompts/list_changed", %{}})
    :ok
  end

  @doc """
  Sends a tools list changed notification.

  **Must be called from a callback** — see `send_resources_list_changed/0` for details.
  """
  @spec send_tools_list_changed :: :ok
  def send_tools_list_changed do
    send(session(), {:send_notification, "notifications/tools/list_changed", %{}})
    :ok
  end

  @doc """
  Sends a log message to the client, as a `notifications/message`.

  The notification carries `level` and `data`. `data` is `message` alone, or
  `%{"message" => message, "data" => data}` when `data` is given. Messages below
  the client's log threshold are dropped. Stateless requests receive logs only
  when they declare `io.modelcontextprotocol/logLevel`; HTTP also requires SSE.
  Legacy sessions without a configured threshold receive all levels.

  Returns `:ok` after enqueueing; this does not acknowledge client delivery.

  **Must be called from a callback** — see `send_resources_list_changed/0` for details.
  """
  @spec send_log_message(level :: Logger.level(), message :: String.t(), metadata :: term()) :: :ok
  def send_log_message(level, message, data \\ nil) do
    params = %{"level" => to_string(level), "data" => log_data(message, data)}
    send(session(), {:send_notification, "notifications/message", params})
    :ok
  end

  defp log_data(message, nil), do: message
  defp log_data(message, data), do: %{"message" => message, "data" => data}

  @type progress_token :: String.t() | non_neg_integer
  @type progress_step :: number
  @type progress_total :: number

  @doc """
  Sends a progress notification for an ongoing operation.

  Pass the client's token from `Anubis.Server.Frame.progress_token/1`, the
  current progress value, and optional `:total` and `:message` fields. Call
  only when the request supplies a token. The notification is queued for the
  session serving the callback; `:ok` does not acknowledge client delivery.
  Stateless HTTP delivers progress on the request's response when it accepts SSE.
  """
  @spec send_progress(progress_token, progress_step, opts) :: :ok
        when opts: list({:total, progress_total} | {:message, String.t()})
  def send_progress(progress_token, progress, opts \\ []) do
    total = opts[:total]
    message = opts[:message]
    params = %{"progressToken" => progress_token, "progress" => progress}
    params = if total, do: Map.put(params, "total", total), else: params
    params = if message, do: Map.put(params, "message", message), else: params
    send(session(), {:send_notification, "notifications/progress", params})
    :ok
  end

  @doc """
  Sends a `notifications/tasks/status` notification with the current state of
  the given task.

  **Must be called from a callback** — see
  `send_resources_list_changed/0` for details.

  Per spec (2025-11-25), receivers MAY send these notifications when a task's
  status changes; they are optional and requestors MUST NOT rely on them. This
  helper looks up the task in the configured task store and emits the full
  `Task` projection.
  """
  @spec send_task_status(task_id :: String.t()) :: :ok
  def send_task_status(task_id) when is_binary(task_id) do
    send(session(), {:send_task_status, task_id})
    :ok
  end

  @doc """
  Sends a sampling/createMessage request to the client.

  This is an asynchronous operation. The response will be delivered to your
  `handle_sampling/3` callback.

  `:tools` and `:tool_choice` are MCP 2025-11-25 additions. The client must
  declare the `sampling.tools` capability, and the negotiated protocol version
  must support tool-enabled sampling; otherwise the request is dropped and
  `"failed_send_sampling_request"` is logged.

  A `:tool_choice` is a map such as `%{"mode" => "auto"}` where `mode` is one
  of `"auto"`, `"required"`, or `"none"`.
  """
  @typedoc """
  A tool offered to the client's model during sampling (MCP 2025-11-25).

  The map follows the protocol `Tool` shape and must include `"name"` and an
  object `"inputSchema"`.
  """
  @type sampling_tool :: map()

  @typedoc """
  Controls how the client's model may use sampling tools (MCP 2025-11-25).

  `"mode"` is one of `"auto"`, `"required"`, or `"none"`.
  """
  @type sampling_tool_choice :: %{optional(String.t()) => String.t()}

  @typedoc """
  A `tool_use` block in a sampling result (MCP 2025-11-25).
  """
  @type sampling_tool_use_content :: %{
          required(String.t()) => term()
        }

  @typedoc """
  A `tool_result` block in a sampling request message (MCP 2025-11-25).
  """
  @type sampling_tool_result_content :: %{
          required(String.t()) => term()
        }

  @typedoc """
  A sampling conversation message.

  From MCP 2025-11-25 on, assistant messages may contain `tool_use` content
  and must be followed by a user message containing only matching
  `tool_result` content.
  """
  @type sampling_message :: map()

  @typedoc """
  A sampling result returned by the client to `handle_sampling/3`.

  From MCP 2025-11-25 on, the content may contain `tool_use` blocks.
  """
  @type sampling_result :: map()

  @spec send_sampling_request([sampling_message()], configuration) :: :ok
        when configuration:
               list(
                 {:model_preferences, map() | nil}
                 | {:system_prompt, String.t() | nil}
                 | {:max_tokens, non_neg_integer() | nil}
                 | {:tools, [sampling_tool()] | nil}
                 | {:tool_choice, sampling_tool_choice() | nil}
                 | {:timeout, non_neg_integer() | nil}
               )
  def send_sampling_request(messages, opts \\ []) when is_list(messages) do
    params = %{"messages" => messages}

    params =
      opts
      |> Keyword.take([:model_preferences, :system_prompt, :max_tokens, :tools, :tool_choice])
      |> Enum.reduce(params, fn
        {:model_preferences, prefs}, acc -> Map.put(acc, "modelPreferences", prefs)
        {:system_prompt, prompt}, acc -> Map.put(acc, "systemPrompt", prompt)
        {:max_tokens, max}, acc -> Map.put(acc, "maxTokens", max)
        {:tools, nil}, acc -> acc
        {:tools, tools}, acc -> Map.put(acc, "tools", tools)
        {:tool_choice, nil}, acc -> acc
        {:tool_choice, choice}, acc -> Map.put(acc, "toolChoice", choice)
      end)

    timeout = Keyword.get(opts, :timeout, 30_000)
    send(session(), {:send_sampling_request, params, timeout})
    :ok
  end

  @doc """
  Sends a roots/list request to the client.
  """
  @spec send_roots_request(list({:timeout, non_neg_integer() | nil})) :: :ok
  def send_roots_request(opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    send(session(), {:send_roots_request, timeout})
    :ok
  end

  @doc """
  Sends an `elicitation/create` request to the client.

  Per the MCP 2025-06-18 specification, the server provides a human-readable
  `message` and a restricted-subset JSON `requested_schema` describing the
  expected user input. The client presents this to the user and returns one of
  three actions: `accept` (with content matching the schema), `decline`, or
  `cancel`.

  This is an asynchronous operation. The response will be delivered to your
  `handle_elicitation/3` callback.

  The `requested_schema` is validated synchronously before any wire I/O. The
  client must advertise the `elicitation` capability or the call returns
  `{:error, :capability_not_supported}` after enqueueing.

  ## Schema Subset

    * Top level must be `%{"type" => "object", "properties" => %{...}}`
    * Properties may declare `"type"` of `"string"`, `"number"`, `"integer"`,
      `"boolean"`, or use `"enum"` (string-only)
    * String properties may set `"format"` of `"email"`, `"uri"`, `"date"`,
      or `"date-time"`

  Per the spec, **servers MUST NOT request sensitive information** through
  elicitation.

  ## Example

      defmodule MyServer.Tools.Greet do
        use Anubis.Server.Component, type: :tool

        @impl true
        def execute(_args, frame) do
          Anubis.Server.send_elicitation_request("What's your name?", %{
            "type" => "object",
            "properties" => %{
              "name" => %{"type" => "string", "minLength" => 1}
            },
            "required" => ["name"]
          })

          {:reply, "asked for name", frame}
        end
      end
  """
  @spec send_elicitation_request(String.t(), map(), configuration) ::
          :ok | {:error, term()}
        when configuration: list({:timeout, non_neg_integer() | nil})
  def send_elicitation_request(message, requested_schema, opts \\ [])
      when is_binary(message) and is_map(requested_schema) do
    with :ok <- ElicitationSchema.validate(requested_schema) do
      timeout = Keyword.get(opts, :timeout, 30_000)

      params = %{
        "message" => message,
        "requestedSchema" => requested_schema
      }

      send(session(), {:send_elicitation_request, params, requested_schema, timeout})
      :ok
    end
  end

  @doc """
  Sends a URL-mode `elicitation/create` request to the client.

  URL mode is the out-of-band form of elicitation: the user completes the
  interaction in their browser and the client never sees the sensitive data.
  That makes it the right mode for credentials, third-party OAuth and payment
  flows, all of which in-band form elicitation must never carry.

  Unlike the form-mode call, there is no `requested_schema`: the parameters are
  `url`, the opaque `elicitation_id`, and `message`. The client answers with an
  action and no content.

  The client must declare the `url` elicitation mode
  (`%{"elicitation" => %{"url" => %{}}}`). A client that declares only
  `elicitation: %{}` is form-only by specification, so the request is dropped
  as a missing-capability failure.

  After the interaction finishes, send `notify_elicitation_complete/1`.

  ## Example

      Anubis.Server.send_url_elicitation_request(
        "https://github.com/login/oauth/authorize?client_id=abc",
        "550e8400-e29b-41d4-a716-446655440000",
        "Authorize access to your GitHub repositories"
      )
  """
  @spec send_url_elicitation_request(String.t(), String.t(), String.t(), configuration) ::
          :ok | {:error, term()}
        when configuration: list({:timeout, non_neg_integer() | nil})
  def send_url_elicitation_request(url, elicitation_id, message, opts \\ [])
      when is_binary(url) and is_binary(elicitation_id) and is_binary(message) do
    with :ok <- validate_url(url) do
      timeout = Keyword.get(opts, :timeout, 30_000)

      params = %{
        "mode" => "url",
        "url" => url,
        "elicitationId" => elicitation_id,
        "message" => message
      }

      send(self(), {:send_url_elicitation_request, params, timeout})
      :ok
    end
  end

  @doc """
  Sends a `notifications/elicitation/complete` notification.

  Tells the client that the out-of-band interaction started by a URL-mode
  elicitation finished. Delivery is not guaranteed, so clients must not block
  on it, but it lets them react programmatically.
  """
  @spec notify_elicitation_complete(String.t()) :: :ok
  def notify_elicitation_complete(elicitation_id) when is_binary(elicitation_id) do
    send(self(), {:send_notification, "notifications/elicitation/complete", %{"elicitationId" => elicitation_id}})
    :ok
  end

  defp validate_url(url) do
    case ElicitationSchema.validate_url(url) do
      :ok -> :ok
      {:error, reason, _info} -> {:error, reason}
    end
  end
end
