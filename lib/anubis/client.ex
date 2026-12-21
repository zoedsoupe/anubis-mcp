defmodule Anubis.Client do
  @moduledoc """
  MCP (Model Context Protocol) client for connecting to MCP servers.

  This module provides a fully functional MCP client with automatic supervision,
  transport management, and all standard MCP operations. No macros needed — just
  add it to your supervision tree with the desired configuration.

  ## Usage

  Add the client to your supervision tree:

      children = [
        {Anubis.Client,
         name: MyApp.MCPClient,
         transport: {:stdio, command: "uvx", args: ["mcp-server-anthropic"]},
         client_info: %{"name" => "MyApp", "version" => "1.0.0"},
         capabilities: %{"roots" => %{}},
         protocol_version: "2025-06-18"}
      ]

  Use the client by passing the registered name:

      {:ok, tools} = Anubis.Client.list_tools(MyApp.MCPClient)
      {:ok, result} = Anubis.Client.call_tool(MyApp.MCPClient, "search", %{query: "elixir"})

  ## Capabilities

  Capabilities are passed as a map with string keys:

      %{"roots" => %{}, "sampling" => %{}}

  For convenience, use `parse_capability/2` to build from atoms:

      capabilities =
        [{:sampling, tools?: true}, {:roots, list_changed?: true}]
        |> Enum.reduce(%{}, &Anubis.Client.parse_capability/2)
      # => %{"roots" => %{"listChanged" => true}, "sampling" => %{"tools" => %{}}}

  ## Transport Configuration

  When starting the client, provide transport configuration:

    * `{:stdio, command: "cmd", args: ["arg1", "arg2"]}`
    * `{:streamable_http, url: "http://localhost:8000/mcp"}`

  ## Process Naming

  The `:name` option controls process registration. You can use any valid
  `GenServer.name()` — an atom, a PID, or a `{:via, module, term}` tuple:

      # Atom name
      {Anubis.Client, name: MyApp.MCPClient, transport: ...}

      # For distributed systems with registries (e.g., Horde)
      {Anubis.Client,
       name: {:via, Horde.Registry, {MyCluster, "client_1"}},
       transport_name: {:via, Horde.Registry, {MyCluster, "transport_1"}},
       transport: ...}

  When using via tuples or other non-atom names, you must explicitly provide
  the `:transport_name` option. For atom names, the transport is automatically
  named as `Module.concat(ClientName, "Transport")`.

  ## Dynamic Client Management

  For applications that need to manage multiple client connections dynamically
  (e.g., user-configured MCP servers), use a `DynamicSupervisor`:

      DynamicSupervisor.start_child(
        MyApp.DynamicSupervisor,
        {Anubis.Client,
         name: {:via, Registry, {MyApp.Registry, client_id}},
         transport_name: {:via, Registry, {MyApp.Registry, {client_id, :transport}}},
         transport: {:streamable_http, base_url: url},
         client_info: %{"name" => "MyApp", "version" => "1.0.0"},
         capabilities: %{},
         protocol_version: "2025-06-18"}
      )
  """

  use GenServer
  use Anubis.Logging

  import Peri

  alias Anubis.Client.Cache
  alias Anubis.Client.Elicitation
  alias Anubis.Client.Handlers
  alias Anubis.Client.Operation
  alias Anubis.Client.Request
  alias Anubis.Client.Sampling
  alias Anubis.Client.State
  alias Anubis.Client.Stateless
  alias Anubis.MCP.Error
  alias Anubis.MCP.Message
  alias Anubis.MCP.Response
  alias Anubis.Protocol
  alias Anubis.Telemetry

  require Message

  @client_capabilities ~w(roots sampling elicitation)a

  @default_protocol_version Protocol.latest_version()
  @default_operation_timeout to_timeout(second: 30)

  @protocol_version_key Anubis.Protocol.Schema.protocol_version_key()

  @type t :: GenServer.server()

  @typedoc """
  The connection era the client is in.

  * `:detecting` - started, nothing sent yet
  * `:connecting` - a `server/discover` probe or an `initialize` is in flight
  * `:legacy` - the `initialize` handshake completed
  * `:stateless` - the probe answered in the stateless era
  """
  @type era :: :detecting | :connecting | :legacy | :stateless

  @type capability :: :roots | :sampling | :elicitation
  @type capability_opts :: [list_changed?: boolean(), tools?: boolean(), context?: boolean()]
  @type capabilities_input :: [capability() | {capability(), capability_opts()} | map()]

  @typedoc """
  Progress callback function type.

  Called when progress notifications are received for a specific progress token.

  ## Parameters
    - `progress_token` - String or integer identifier for the progress operation
    - `progress` - Current progress value
    - `total` - Total expected value (nil if unknown)

  ## Returns
    - The return value is ignored
  """
  @type progress_callback ::
          (progress_token :: String.t() | integer(), progress :: number(), total :: number() | nil ->
             any())

  @typedoc """
  Log callback function type.

  Called when log message notifications are received from the server.

  ## Parameters
    - `level` - Log level as a string (e.g., "debug", "info", "warning", "error")
    - `data` - Log message data, typically a map with message details
    - `logger` - Optional logger name identifying the source

  ## Returns
    - The return value is ignored
  """
  @type log_callback ::
          (level :: String.t(), data :: term(), logger :: String.t() | nil -> any())

  @typedoc """
  Root directory specification.

  Represents a root directory that the client has access to.

  ## Fields
    - `:uri` - File URI for the root directory (e.g., "file:///home/user/project")
    - `:name` - Optional human-readable name for the root
  """
  @type root :: %{
          uri: String.t(),
          name: String.t() | nil
        }

  @typedoc """
  MCP client transport options

  - `:layer` - The transport layer to use, either `Anubis.Transport.STDIO` or `Anubis.Transport.StreamableHTTP` (required)
  - `:name` - The transport optional custom name
  """
  @type transport ::
          list(
            {:layer,
             Anubis.Transport.STDIO
             | Anubis.Transport.StreamableHTTP}
            | {:name, GenServer.server()}
          )

  @typedoc """
  MCP client metadata info

  - `:name` - The name of the client (required)
  - `:version` - The version of the client
  """
  @type client_info :: %{
          required(:name | String.t()) => String.t(),
          optional(:version | String.t()) => String.t()
        }

  @typedoc """
  MCP client capabilities

  - `:roots` - Capabilities related to the roots resource
    - `:listChanged` - Whether the client can handle listChanged notifications
  - `:sampling` - Capabilities related to sampling
    - `:tools` - Whether the client supports the `tools` and `toolChoice`
      parameters in sampling requests (2025-11-25)
    - `:context` - Whether the client supports the soft-deprecated
      `includeContext` values `"thisServer"` and `"allServers"`
  - `:elicitation` - Capabilities related to elicitation (server-initiated user input requests, 2025-06-18)

  MCP describes these client capabilities on its [specification](https://spec.modelcontextprotocol.io/specification/2025-06-18/client/)
  """
  @type capabilities :: %{
          optional(:roots | String.t()) => %{
            optional(:listChanged | String.t()) => boolean
          },
          optional(:sampling | String.t()) => %{
            optional(:tools | String.t()) => map(),
            optional(:context | String.t()) => map()
          },
          optional(:elicitation | String.t()) => %{}
        }

  @typedoc """
  MCP client initialization options

  - `:name` - Following the `GenServer` patterns described on "Name registration".
  - `:transport` - The MCP transport options
  - `:client_info` - Information about the client
  - `:capabilities` - Client capabilities to advertise to the MCP server
  - `:protocol_version` - Protocol version to use (defaults to the latest supported version)

  Any other option support by `GenServer`.
  """
  @type option ::
          {:name, GenServer.name()}
          | {:transport, transport}
          | {:client_info, map}
          | {:capabilities, map}
          | {:protocol_version, String.t()}
          | GenServer.option()

  defschema(:parse_options, [
    {:name, {{:custom, &Anubis.genserver_name/1}, {:default, __MODULE__}}},
    {:transport, {:required, {:custom, &Anubis.client_transport/1}}},
    {:client_info, {:required, :map}},
    {:capabilities, {:required, :map}},
    {:protocol_version, {:string, {:default, @default_protocol_version}}},
    {:timeout, {:integer, {:default, @default_operation_timeout}}}
  ])

  defschema(:request_opts, %{
    cursor: :string,
    timeout: {:integer, {:gt, 0}},
    progress: %{
      token: {:either, {:string, :integer}},
      callback: {:custom, &__MODULE__.validate_progress_callback/1}
    }
  })

  @request_opts [:cursor, :timeout, :progress]

  @doc false
  def validate_progress_callback(cb) when is_function(cb, 3), do: :ok

  def validate_progress_callback(cb) do
    {:error, "expected a 3-arity progress callback, got: #{inspect(cb)}", []}
  end

  @doc """
  Guard to check if an atom is a valid client capability.
  """
  defguard is_client_capability(capability) when capability in @client_capabilities

  @doc """
  Guard to check if a capability is supported by checking map keys.
  """
  defguard is_supported_capability(capabilities, capability)
           when is_map_key(capabilities, capability)

  @doc """
  Converts a capability atom or tuple into a map entry.

  Useful for building capability maps from ergonomic shorthand:

      capabilities =
        [{:sampling, tools?: true}, {:roots, list_changed?: true}]
        |> Enum.reduce(%{}, &Anubis.Client.parse_capability/2)
      # => %{"roots" => %{"listChanged" => true}, "sampling" => %{"tools" => %{}}}

  `:tools?` is only valid for `:sampling`; it declares the client's support
  for tool-enabled sampling requests. `:context?` declares support for the
  soft-deprecated `includeContext` values `"thisServer"` and `"allServers"`.

  `:list_changed?` is only valid for `:roots`: it is the single client
  capability carrying a `listChanged` flag in the MCP schema. Passing it
  with any other capability raises.
  """
  @spec parse_capability(capability() | {capability(), capability_opts()}, map()) :: map()
  def parse_capability(capability, %{} = capabilities) when is_client_capability(capability) do
    Map.put(capabilities, to_string(capability), %{})
  end

  def parse_capability({:roots, opts}, %{} = capabilities) do
    entry =
      case opts[:list_changed?] do
        nil -> %{}
        list_changed? -> %{"listChanged" => list_changed?}
      end

    Map.put(capabilities, "roots", entry)
  end

  def parse_capability({:sampling, opts}, %{} = capabilities) do
    if Keyword.has_key?(opts, :list_changed?) do
      raise ArgumentError,
            "list_changed? is only valid for :roots, the only client capability with a " <>
              "listChanged flag in the MCP schema, got: :sampling"
    end

    entry =
      %{}
      |> then(fn entry -> if opts[:tools?], do: Map.put(entry, "tools", %{}), else: entry end)
      |> then(fn entry -> if opts[:context?], do: Map.put(entry, "context", %{}), else: entry end)

    Map.put(capabilities, "sampling", entry)
  end

  def parse_capability({capability, opts}, %{} = capabilities) when is_client_capability(capability) do
    if Keyword.has_key?(opts, :list_changed?) do
      raise ArgumentError,
            "list_changed? is only valid for :roots, the only client capability with a " <>
              "listChanged flag in the MCP schema, got: #{inspect(capability)}"
    end

    Map.put(capabilities, to_string(capability), %{})
  end

  # Supervision integration

  @doc """
  Returns a child specification for starting the client under a supervisor.

  This starts a supervision tree containing both the client GenServer and
  the configured transport process, linked with a `:one_for_all` strategy.
  """
  def child_spec(opts) do
    id = opts[:name] || __MODULE__

    %{
      id: id,
      start: {Anubis.Client.Supervisor, :start_link, [opts]},
      type: :supervisor,
      restart: :permanent
    }
  end

  @doc """
  Starts the client supervision tree (client + transport).

  This is the primary entry point for starting a client. It creates a supervisor
  that manages both the client GenServer and the transport process.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    Anubis.Client.Supervisor.start_link(opts)
  end

  @doc false
  @spec start_link_server(Enumerable.t(option)) :: GenServer.on_start()
  def start_link_server(opts) do
    opts = parse_options!(opts)

    protocol_version = opts[:protocol_version]
    layer = opts[:transport][:layer]

    # the version must be registered and served by the transport's era, not
    # necessarily handshake-negotiable: a stateless version connects through
    # the server/discover probe instead of initialize
    with {:ok, _module} <- Protocol.get_module(protocol_version),
         :ok <- Protocol.validate_transport(protocol_version, layer) do
      GenServer.start_link(__MODULE__, Map.new(opts), name: opts[:name])
    else
      {:error, %Error{} = error} ->
        {:error, error}

      :error ->
        data = %{version: protocol_version, supported: Protocol.supported_versions()}
        {:error, Error.protocol(:invalid_params, data)}
    end
  end

  # Public API

  @spec request(t(), String.t(), map(), keyword()) :: {:ok, Response.t()} | :pong | {:error, Error.t()}
  defp request(client, method, params, opts) do
    with :ok <- validate_request_opts(opts) do
      operation =
        Operation.new(%{
          method: method,
          params: params,
          progress_opts: Keyword.get(opts, :progress),
          timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
        })

      buffer_timeout = operation.timeout + to_timeout(second: 1)
      GenServer.call(client, {:operation, operation}, buffer_timeout)
    end
  end

  @spec validate_request_opts(keyword()) :: :ok | {:error, Error.t()}
  defp validate_request_opts(opts) do
    case Keyword.keys(opts) -- @request_opts do
      [] ->
        case request_opts(Map.new(opts)) do
          {:ok, _} ->
            :ok

          {:error, errors} ->
            {:error, Error.protocol(:invalid_params, %{errors: Enum.map(errors, &Peri.Error.error_to_map/1)})}
        end

      unknown ->
        {:error, Error.protocol(:invalid_params, %{unknown_options: unknown, allowed: @request_opts})}
    end
  end

  @spec pagination_params(keyword()) :: map()
  defp pagination_params(opts) do
    case Keyword.get(opts, :cursor) do
      nil -> %{}
      cursor -> %{"cursor" => cursor}
    end
  end

  @doc """
  Sends a ping request to the server to check connection health. Returns `:pong` if successful.

  Unlike the other operations, a successful ping returns the bare atom
  `:pong` rather than `{:ok, %Anubis.MCP.Response{}}`: the MCP `ping`
  result is empty, so there is no payload to carry.

  The stateless era (2026-07-28) removed `ping`; against a server detected
  as stateless this returns `{:error, %Anubis.MCP.Error{}}` with reason
  `:method_not_found` and `era: :stateless` in the error data.

  ## Options

    * `:timeout` - Request timeout in milliseconds (default: 30s)
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec ping(t, keyword) :: :pong | {:error, Error.t()}
  def ping(client, opts \\ []) when is_list(opts) do
    request(client, "ping", %{}, opts)
  end

  @doc """
  Lists available resources from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_resources(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_resources(client, opts \\ []) do
    request(client, "resources/list", pagination_params(opts), opts)
  end

  @doc """
  Lists available resource templates from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_resource_templates(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_resource_templates(client, opts \\ []) do
    request(client, "resources/templates/list", pagination_params(opts), opts)
  end

  @doc """
  Reads a specific resource from the server.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec read_resource(t, String.t(), keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def read_resource(client, uri, opts \\ []) do
    request(client, "resources/read", %{"uri" => uri}, opts)
  end

  @doc """
  Subscribes to updates for a specific resource URI.

  After a successful subscribe, the server may send `notifications/resources/updated`
  notifications for this URI. The server must declare the `resources.subscribe`
  capability for this method to succeed.

  The stateless era (2026-07-28) removed `resources/subscribe`; against a
  server detected as stateless this returns `{:error, %Anubis.MCP.Error{}}`
  with reason `:method_not_found` and `era: :stateless` in the error data.

  ## Options

    * `:timeout` - Request timeout in milliseconds
  """
  @spec subscribe_resource(t, String.t(), keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def subscribe_resource(client, uri, opts \\ []) do
    request(client, "resources/subscribe", %{"uri" => uri}, opts)
  end

  @doc """
  Unsubscribes from updates for a previously-subscribed resource URI.

  The stateless era (2026-07-28) removed `resources/unsubscribe`; against a
  server detected as stateless this returns `{:error, %Anubis.MCP.Error{}}`
  with reason `:method_not_found` and `era: :stateless` in the error data.

  ## Options

    * `:timeout` - Request timeout in milliseconds
  """
  @spec unsubscribe_resource(t, String.t(), keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def unsubscribe_resource(client, uri, opts \\ []) do
    request(client, "resources/unsubscribe", %{"uri" => uri}, opts)
  end

  @doc """
  Lists available prompts from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_prompts(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_prompts(client, opts \\ []) do
    request(client, "prompts/list", pagination_params(opts), opts)
  end

  @doc """
  Gets a specific prompt from the server.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec get_prompt(t, String.t(), map() | nil, keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def get_prompt(client, name, arguments \\ nil, opts \\ []) do
    params = %{"name" => name}
    params = if arguments, do: Map.put(params, "arguments", arguments), else: params

    request(client, "prompts/get", params, opts)
  end

  @doc """
  Lists available tools from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_tools(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_tools(client, opts \\ []) do
    request(client, "tools/list", pagination_params(opts), opts)
  end

  @doc """
  Calls a tool on the server.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec call_tool(t, String.t(), map() | nil, keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def call_tool(client, name, arguments \\ nil, opts \\ []) do
    params = %{"name" => name}
    params = if arguments, do: Map.put(params, "arguments", arguments), else: params

    request(client, "tools/call", params, opts)
  end

  @doc """
  Merges additional capabilities into the client's capabilities.
  """
  @spec merge_capabilities(t, map(), opts :: Keyword.t()) :: map()
  def merge_capabilities(client, additional_capabilities, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:merge_capabilities, additional_capabilities}, timeout)
  end

  @doc """
  Gets the server's capabilities as reported during initialization.

  Returns `nil` if the client has not been initialized yet.
  """
  @spec get_server_capabilities(t, opts :: Keyword.t()) :: map() | nil
  def get_server_capabilities(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :get_server_capabilities, timeout)
  end

  @doc """
  Gets the server's information as reported during initialization.

  Returns `nil` if the client has not been initialized yet.
  """
  @spec get_server_info(t, opts :: Keyword.t()) :: map() | nil
  def get_server_info(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :get_server_info, timeout)
  end

  @doc """
  Returns the connection era the client is in.

  * `:detecting` - the client started and has sent nothing yet
  * `:connecting` - a `server/discover` probe or an `initialize` handshake is in flight
  * `:legacy` - the client talks to the server through the `initialize` handshake
  * `:stateless` - the server answered the probe in the stateless era: no
    session exists, and every request carries its `_meta`

  ## Options

    * `:timeout` - Call timeout in milliseconds (default: 5s)
  """
  @spec get_era(t(), opts :: Keyword.t()) :: era()
  def get_era(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :get_era, timeout)
  end

  @doc """
  Blocks until the client has completed the MCP initialization handshake.

  Returns `:ok` once the server capabilities have been received.
  If the server has already been initialized, returns immediately.
  Otherwise, the caller is parked until the initialization response arrives
  or the GenServer call times out. Initialization failures return `{:error, error}`.
  An HTTP authorization challenge is preserved in `error.data.original_reason`
  as `{:authorization_required, challenge}` for `Anubis.Client.Authorization.discover/2`.

  ## Options

    * `:timeout` - Maximum time to wait in milliseconds (default: 30s)

  ## Examples

      {:ok, _supervisor} = Anubis.Client.start_link(opts)
      :ok = Anubis.Client.await_ready(MyApp.MCPClient, timeout: 10_000)
      {:ok, tools} = Anubis.Client.list_tools(MyApp.MCPClient)
  """
  @spec await_ready(t, keyword()) :: :ok | {:error, Error.t()}
  def await_ready(client, opts \\ []) do
    timeout = opts[:timeout] || @default_operation_timeout
    GenServer.call(client, :await_ready, timeout)
  end

  @doc """
  Sets the minimum log level for the server to send log messages.

  ## Parameters

    * `client` - The client process
    * `level` - The minimum log level (debug, info, notice, warning, error, critical, alert, emergency)

  Returns {:ok, result} if successful, {:error, reason} otherwise.

  The stateless era (2026-07-28) removed `logging/setLevel`; against a server
  detected as stateless this returns `{:error, %Anubis.MCP.Error{}}` with
  reason `:method_not_found` and `era: :stateless` in the error data.
  """
  @spec set_log_level(t, String.t()) :: {:ok, Response.t()} | {:error, Error.t()}
  def set_log_level(client, level) when level in ~w(debug info notice warning error critical alert emergency) do
    request(client, "logging/setLevel", %{"level" => level}, [])
  end

  @doc """
  Requests autocompletion suggestions for prompt arguments or resource URIs.

  ## Parameters

    * `client` - The client process
    * `ref` - Reference to what is being completed (required)
      * For prompts: `%{"type" => "ref/prompt", "name" => prompt_name}`
      * For resources: `%{"type" => "ref/resource", "uri" => resource_uri}`
    * `argument` - The argument being completed (required)
      * `%{"name" => arg_name, "value" => current_value}`
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
      * `:progress` - Progress tracking options
        * `:token` - A unique token to track progress (string or integer)
        * `:callback` - A function to call when progress updates are received

  ## Returns

  Returns `{:ok, response}` with completion suggestions if successful, or `{:error, reason}` if an error occurs.

  The response result contains a "completion" object with:
  * `values` - List of completion suggestions (maximum 100)
  * `total` - Optional total number of matching items
  * `hasMore` - Boolean indicating if more results are available
  """
  @spec complete(t, map(), map(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def complete(client, ref, argument, opts \\ []) do
    params = %{
      "ref" => ref,
      "argument" => argument
    }

    request(client, "completion/complete", params, opts)
  end

  @doc """
  Registers a callback function to be called when log messages are received.

  ## Parameters

    * `client` - The client process
    * `callback` - A function that takes three arguments: level, data, and logger name

  The callback function will be called whenever a log message notification is received.
  """
  @spec register_log_callback(t, log_callback(), opts :: Keyword.t()) :: :ok
  def register_log_callback(client, callback, opts \\ []) when is_function(callback, 3) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:register_log_callback, callback}, timeout)
  end

  @doc """
  Unregisters a previously registered log callback.

  ## Parameters

    * `client` - The client process
    * `callback` - The callback function to unregister
  """
  @spec unregister_log_callback(t, opts :: Keyword.t()) :: :ok
  def unregister_log_callback(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :unregister_log_callback, timeout)
  end

  @doc """
  Registers a callback function to be called when progress notifications are received
  for the specified progress token.

  ## Parameters

    * `client` - The client process
    * `progress_token` - The progress token to watch for (string or integer)
    * `callback` - A function that takes three arguments: progress_token, progress, and total

  The callback function will be called whenever a progress notification with the
  matching token is received.
  """
  @spec register_progress_callback(
          t,
          String.t() | integer(),
          progress_callback(),
          opts :: Keyword.t()
        ) ::
          :ok
  def register_progress_callback(client, progress_token, callback, opts \\ [])
      when is_function(callback, 3) and (is_binary(progress_token) or is_integer(progress_token)) do
    timeout = opts[:timeout] || to_timeout(second: 5)

    GenServer.call(
      client,
      {:register_progress_callback, progress_token, callback},
      timeout
    )
  end

  @doc """
  Unregisters a previously registered progress callback for the specified token.

  ## Parameters

    * `client` - The client process
    * `progress_token` - The progress token to stop watching (string or integer)
  """
  @spec unregister_progress_callback(t, String.t() | integer(), opts :: Keyword.t()) ::
          :ok
  def unregister_progress_callback(client, progress_token, opts \\ [])
      when is_binary(progress_token) or is_integer(progress_token) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:unregister_progress_callback, progress_token}, timeout)
  end

  @doc """
  Sends a progress notification to the server for a long-running operation.

  ## Parameters

    * `client` - The client process
    * `progress_token` - The progress token provided in the original request (string or integer)
    * `progress` - The current progress value (number)
    * `total` - The optional total value for the operation (number)

  Returns `:ok` if notification was sent successfully, or `{:error, reason}` otherwise.
  """
  @spec send_progress(
          t,
          String.t() | integer(),
          number(),
          number() | nil,
          opts :: Keyword.t()
        ) ::
          :ok | {:error, term()}
  def send_progress(client, progress_token, progress, total \\ nil, opts \\ [])
      when is_number(progress) and (is_binary(progress_token) or is_integer(progress_token)) do
    timeout = opts[:timeout] || to_timeout(second: 5)

    GenServer.call(
      client,
      {:send_progress, progress_token, progress, total},
      timeout
    )
  end

  @doc """
  Cancels an in-progress request.

  ## Parameters

    * `client` - The client process
    * `request_id` - The ID of the request to cancel
    * `reason` - Optional reason for cancellation

  ## Returns

    * `:ok` if the cancellation was successful
    * `{:error, reason}` if an error occurred
    * `{:not_found, request_id}` if the request ID was not found
  """
  @spec cancel_request(t, String.t(), String.t(), opts :: Keyword.t()) ::
          :ok | {:error, Error.t()}
  def cancel_request(client, request_id, reason \\ "client_cancelled", opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:cancel_request, request_id, reason}, timeout)
  end

  @doc """
  Cancels all pending requests.

  ## Parameters

    * `client` - The client process
    * `reason` - Optional reason for cancellation (defaults to "client_cancelled")

  ## Returns

    * `{:ok, requests}` - A list of the Request structs that were cancelled
    * `{:error, reason}` - If an error occurred
  """
  @spec cancel_all_requests(t, String.t(), opts :: Keyword.t()) ::
          {:ok, list(Request.t())} | {:error, Error.t()}
  def cancel_all_requests(client, reason \\ "client_cancelled", opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:cancel_all_requests, reason}, timeout)
  end

  @doc """
  Adds a root directory to the client's roots list.

  ## Parameters

    * `client` - The client process
    * `uri` - The URI of the root directory (must start with "file://")
    * `name` - Optional human-readable name for the root
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec add_root(t, String.t(), String.t() | nil, opts :: Keyword.t()) :: :ok
  def add_root(client, uri, name \\ nil, opts \\ []) when is_binary(uri) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:add_root, uri, name}, timeout)
  end

  @doc """
  Removes a root directory from the client's roots list.

  ## Parameters

    * `client` - The client process
    * `uri` - The URI of the root directory to remove
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec remove_root(t, String.t(), opts :: Keyword.t()) :: :ok
  def remove_root(client, uri, opts \\ []) when is_binary(uri) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:remove_root, uri}, timeout)
  end

  @doc """
  Gets a list of all root directories.

  ## Parameters

    * `client` - The client process
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec list_roots(t, opts :: Keyword.t()) :: [map()]
  def list_roots(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :list_roots, timeout)
  end

  @doc """
  Clears all root directories.

  ## Parameters

    * `client` - The client process
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec clear_roots(t, opts :: Keyword.t()) :: :ok
  def clear_roots(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :clear_roots, timeout)
  end

  @doc """
  Registers a callback function to handle sampling requests from the server.

  The callback function will be called when the server sends a `sampling/createMessage` request.
  The callback should implement user approval and return the LLM response.

  Starting with MCP 2025-11-25, a request may also carry `"tools"` and
  `"toolChoice"` parameters. Clients declaring `{:sampling, tools?: true}`
  receive those requests; clients that did not declare `sampling.tools` get a
  JSON-RPC `-32602` error instead of a callback invocation.

  ## Callback Function

  The callback receives the sampling parameters and must return:
  - `{:ok, response_map}` - Where response_map contains:
    - `"role"` - Usually "assistant"
    - `"content"` - A content block or list of content blocks. In addition to
      text, image, and audio blocks, a tool-enabled response may contain
      `%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}`
      blocks.
    - `"model"` - The model that was used
    - `"stopReason"` - Why generation stopped (e.g., "endTurn" or "toolUse")
  - `{:error, reason}` - If the user rejects or an error occurs

  When continuing a tool conversation, the server sends the assistant
  `tool_use` blocks back in a user message containing only matching
  `tool_result` blocks.
  """
  @spec register_sampling_callback(
          t,
          (map() -> {:ok, map()} | {:error, String.t()})
        ) :: :ok
  def register_sampling_callback(client, callback) when is_function(callback, 1) do
    GenServer.call(client, {:register_sampling_callback, callback})
  end

  @doc """
  Unregisters the sampling callback.
  """
  @spec unregister_sampling_callback(t) :: :ok
  def unregister_sampling_callback(client) do
    GenServer.call(client, :unregister_sampling_callback)
  end

  @typedoc """
  Elicitation callback function type.

  Called when the server sends an `elicitation/create` request. The callback
  receives the human-readable `message` and the `requestedSchema` (a restricted
  JSON Schema subset). It must return one of:

    * `{:accept, content}` — user submitted `content` (a flat map matching the schema)
    * `:decline` — user explicitly declined
    * `:cancel` — user dismissed without an explicit choice
    * `{:error, reason}` — internal error; sent back as a JSON-RPC error
  """
  @type elicitation_callback ::
          (message :: String.t(), requested_schema :: map() ->
             {:accept, map()} | :decline | :cancel | {:error, String.t()})

  @doc """
  Registers a callback function to handle elicitation requests from the server.

  The client must advertise the `elicitation` capability during initialization
  for servers to send `elicitation/create` requests.

  Per the MCP specification, the client SHOULD present the request to the user
  with clear UI, allow them to review and modify their response, and provide
  decline/cancel options.
  """
  @spec register_elicitation_callback(t, elicitation_callback) :: :ok
  def register_elicitation_callback(client, callback) when is_function(callback, 2) do
    GenServer.call(client, {:register_elicitation_callback, callback})
  end

  @doc """
  Unregisters the elicitation callback.
  """
  @spec unregister_elicitation_callback(t) :: :ok
  def unregister_elicitation_callback(client) do
    GenServer.call(client, :unregister_elicitation_callback)
  end

  @typedoc """
  URL-mode elicitation callback function type.

  Called when the server sends an `elicitation/create` with `mode: "url"`. The
  callback receives the `url` the user should open, the opaque
  `elicitation_id`, and the `message` explaining why. It must return one of:

    * `:accept` — user consented to the out-of-band interaction
    * `:decline` — user explicitly declined
    * `:cancel` — user dismissed without an explicit choice
    * `{:error, reason}` — internal error; sent back as a JSON-RPC error

  An out-of-band response never carries `content`: the interaction happens
  outside the client, which only learns the outcome from a
  `notifications/elicitation/complete` notification.
  """
  @type url_elicitation_callback ::
          (url :: String.t(), elicitation_id :: String.t(), message :: String.t() ->
             :accept | :decline | :cancel | {:error, String.t()})

  @doc """
  Registers a callback function to handle URL-mode elicitation requests.

  Separate from the form-mode callback because the arguments and the possible
  answers differ: URL mode has no `requestedSchema` and never returns content.

  The client must advertise the `elicitation` capability with the `url` mode
  (`%{"elicitation" => %{"url" => %{}}}`) for servers to send these requests.
  """
  @spec register_url_elicitation_callback(t, url_elicitation_callback) :: :ok
  def register_url_elicitation_callback(client, callback) when is_function(callback, 3) do
    GenServer.call(client, {:register_url_elicitation_callback, callback})
  end

  @doc """
  Unregisters the URL-mode elicitation callback.
  """
  @spec unregister_url_elicitation_callback(t) :: :ok
  def unregister_url_elicitation_callback(client) do
    GenServer.call(client, :unregister_url_elicitation_callback)
  end

  @typedoc """
  Elicitation completion callback function type.

  Called with the `elicitation_id` when the server reports that a URL-mode
  elicitation finished out of band. Delivery is not guaranteed, so this is an
  affordance, not something to block on.
  """
  @type elicitation_complete_callback :: (elicitation_id :: String.t() -> any())

  @doc """
  Registers a callback for `notifications/elicitation/complete`.
  """
  @spec register_elicitation_complete_callback(t, elicitation_complete_callback) :: :ok
  def register_elicitation_complete_callback(client, callback) when is_function(callback, 1) do
    GenServer.call(client, {:register_elicitation_complete_callback, callback})
  end

  @doc """
  Unregisters the `notifications/elicitation/complete` callback.
  """
  @spec unregister_elicitation_complete_callback(t) :: :ok
  def unregister_elicitation_complete_callback(client) do
    GenServer.call(client, :unregister_elicitation_complete_callback)
  end

  @doc """
  Closes the client connection and terminates the process.
  """
  @spec close(t) :: :ok
  def close(client) do
    GenServer.cast(client, :close)
  end

  # GenServer Callbacks

  @impl true
  def init(%{} = opts) do
    layer = opts.transport[:layer]
    name = opts.transport[:name] || layer
    protocol_version = opts.protocol_version
    transport = %{layer: layer, name: name}

    transport_parse_state =
      if function_exported?(layer, :transport_init, 1) do
        {:ok, ps} = layer.transport_init()
        ps
      end

    state =
      State.new(%{
        client_info: opts.client_info,
        capabilities: opts.capabilities,
        protocol_version: protocol_version,
        transport: transport,
        timeout: opts.timeout,
        transport_parse_state: transport_parse_state
      })

    client_name = get_in(opts, [:client_info, "name"])

    Logger.metadata(
      mcp_client: opts.name,
      mcp_client_name: client_name,
      mcp_transport: opts.transport
    )

    Logging.client_event("initializing", %{
      protocol_version: protocol_version,
      capabilities: opts.capabilities,
      transport: layer
    })

    Telemetry.execute(
      Telemetry.event_client_init(),
      %{system_time: System.system_time()},
      %{
        client_name: client_name,
        transport: transport,
        protocol_version: protocol_version,
        capabilities: opts.capabilities
      }
    )

    {:ok, state, :hibernate}
  end

  @impl true
  def handle_call({:operation, %Operation{}}, _from, %{initialization_error: %Error{} = error} = state) do
    {:reply, {:error, error}, state}
  end

  def handle_call({:operation, %Operation{} = operation}, from, state) do
    method = operation.method

    params = build_operation_params(state, operation)
    operation = %{operation | params: params}

    with :ok <- Stateless.validate_method(state.era, method),
         :ok <- State.validate_capability(state, method),
         {request_id, updated_state} =
           State.add_request_from_operation(state, operation, from),
         {:ok, request_data} <- encode_request(state, method, params, request_id),
         :ok <- send_to_transport(state.transport, request_data, timeout: operation.timeout) do
      Telemetry.execute(
        Telemetry.event_client_request(),
        %{system_time: System.system_time()},
        %{method: method, request_id: request_id}
      )

      {:noreply, updated_state}
    else
      err -> {:reply, err, state}
    end
  end

  def handle_call({:merge_capabilities, additional_capabilities}, _from, state) do
    updated = State.merge_capabilities(state, additional_capabilities)
    {:reply, updated.capabilities, updated}
  end

  def handle_call(:get_server_capabilities, _from, state) do
    {:reply, State.get_server_capabilities(state), state}
  end

  def handle_call(:get_server_info, _from, state) do
    {:reply, State.get_server_info(state), state}
  end

  def handle_call(:get_era, _from, state) do
    {:reply, State.get_era(state), state}
  end

  def handle_call(:await_ready, _from, %{initialization_error: %Error{} = error} = state) do
    {:reply, {:error, error}, state}
  end

  def handle_call(:await_ready, _from, %{server_capabilities: caps} = state) when not is_nil(caps) do
    {:reply, :ok, state}
  end

  def handle_call(:await_ready, from, state) do
    {:noreply, %{state | ready_waiters: [from | state.ready_waiters]}}
  end

  def handle_call({:register_log_callback, callback}, _from, state) do
    {:reply, :ok, State.set_log_callback(state, callback)}
  end

  def handle_call(:unregister_log_callback, _from, state) do
    {:reply, :ok, State.clear_log_callback(state)}
  end

  def handle_call({:register_sampling_callback, callback}, _from, state) do
    {:reply, :ok, State.set_sampling_callback(state, callback)}
  end

  def handle_call(:unregister_sampling_callback, _from, state) do
    {:reply, :ok, State.clear_sampling_callback(state)}
  end

  def handle_call({:register_elicitation_callback, callback}, _from, state) do
    {:reply, :ok, State.set_elicitation_callback(state, callback)}
  end

  def handle_call(:unregister_elicitation_callback, _from, state) do
    {:reply, :ok, State.clear_elicitation_callback(state)}
  end

  def handle_call({:register_url_elicitation_callback, callback}, _from, state) do
    {:reply, :ok, State.set_url_elicitation_callback(state, callback)}
  end

  def handle_call(:unregister_url_elicitation_callback, _from, state) do
    {:reply, :ok, State.clear_url_elicitation_callback(state)}
  end

  def handle_call({:register_elicitation_complete_callback, callback}, _from, state) do
    {:reply, :ok, State.set_elicitation_complete_callback(state, callback)}
  end

  def handle_call(:unregister_elicitation_complete_callback, _from, state) do
    {:reply, :ok, State.clear_elicitation_complete_callback(state)}
  end

  def handle_call({:register_progress_callback, token, callback}, _from, state) do
    {:reply, :ok, State.register_progress_callback(state, token, callback)}
  end

  def handle_call({:unregister_progress_callback, token}, _from, state) do
    {:reply, :ok, State.unregister_progress_callback(state, token)}
  end

  def handle_call({:send_progress, progress_token, progress, total}, _from, state) do
    {:reply,
     with {:ok, notification} <-
            Message.encode_progress_notification(%{
              "progressToken" => progress_token,
              "progress" => progress,
              "total" => total
            }) do
       send_to_transport(state.transport, notification, timeout: state.timeout)
     end, state}
  end

  def handle_call({:add_root, uri, name}, _from, state) do
    {:reply, :ok, State.add_root(state, uri, name), {:continue, :roots_list_changed}}
  end

  def handle_call({:remove_root, uri}, _from, state) do
    {:reply, :ok, State.remove_root(state, uri), {:continue, :roots_list_changed}}
  end

  def handle_call(:list_roots, _from, state) do
    {:reply, State.list_roots(state), state}
  end

  def handle_call(:clear_roots, _from, state) do
    {:reply, :ok, State.clear_roots(state), {:continue, :roots_list_changed}}
  end

  def handle_call({:cancel_request, request_id, reason}, _from, state) do
    with true <- Map.has_key?(state.pending_requests, request_id),
         :ok <- send_cancellation(state, request_id, reason) do
      {request, updated_state} = State.remove_request(state, request_id)

      error =
        Error.transport(:request_cancelled, %{
          message: "Request cancelled by client",
          reason: reason
        })

      GenServer.reply(request.from, {:error, error})
      {:reply, :ok, updated_state}
    else
      false -> {:reply, Error.transport(:request_not_found), state}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:cancel_all_requests, reason}, _from, state) do
    pending_requests = State.list_pending_requests(state)

    if Enum.empty?(pending_requests) do
      {:reply, {:ok, []}, state}
    else
      cancelled_requests =
        for request <- pending_requests do
          _ = send_cancellation(state, request.id, reason)

          error =
            Error.transport(:request_cancelled, %{
              message: "Request cancelled by client",
              reason: reason
            })

          GenServer.reply(request.from, {:error, error})

          request
        end

      {:reply, {:ok, cancelled_requests}, %{state | pending_requests: %{}}}
    end
  end

  @impl true
  def handle_continue(:roots_list_changed, %{era: :stateless} = state) do
    # notifications/roots/list_changed is gone from the stateless dialect: the
    # roots live on local state, but there is no way to announce them
    Logging.client_event("roots_list_changed_skipped", %{era: :stateless}, level: :debug)
    {:noreply, state}
  end

  def handle_continue(:roots_list_changed, state) do
    Task.start(fn -> send_roots_list_changed_notification(state) end)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  def handle_cast(:session_expired, state) do
    Logging.client_event("session_expired", %{}, level: :warning)
    {:noreply, state}
  end

  # Era detection. A `:connect` cast (sent by the transports on start) probes
  # `server/discover` first; a server that answers in the stateless era is used
  # statelessly from then on, and every other probe outcome falls back to the
  # legacy `initialize` handshake below. Detection acts only while `:detecting`:
  # while `:connecting` it is already in flight, and a ready era ignores it.

  def handle_cast(:connect, %{era: :detecting} = state) do
    state = %{state | discover_probe_retries: 0}

    case Stateless.probe_version(state.protocol_version) do
      nil -> fallback_to_initialize(state)
      version -> send_discover_probe(state, version)
    end
  rescue
    e ->
      err = Exception.format(:error, e, __STACKTRACE__)
      Logging.client_event("initialization_failed", %{error: err})
      {:stop, :unexpected, state}
  end

  def handle_cast(:connect, state) do
    Logging.client_event("connect_ignored", %{era: state.era}, level: :warning)
    {:noreply, state}
  end

  # `:initialize` keeps its documented meaning of "force the legacy handshake":
  # it drops any pending discover probe first, so a late probe answer cannot
  # flip an already-initialized client into the stateless era.
  def handle_cast(:initialize, %{era: :stateless} = state) do
    Logging.client_event("initialize_ignored", %{era: :stateless}, level: :warning)
    {:noreply, state}
  end

  def handle_cast(:initialize, state) do
    state
    |> State.remove_discover_probe()
    |> fallback_to_initialize()
  rescue
    e ->
      err = Exception.format(:error, e, __STACKTRACE__)
      Logging.client_event("initialization_failed", %{error: err})
      {:stop, :unexpected, state}
  end

  @impl true
  def handle_cast({:response, response_data}, state) do
    case parse_response(response_data, state) do
      {:ok, messages, state} ->
        handle_response_messages(messages, state)

      {:error, error} ->
        Logging.client_event("decode_failed", %{error: error}, level: :warning)
        {:noreply, state}
    end
  rescue
    e ->
      err = Exception.format(:error, e, __STACKTRACE__)
      Logging.client_event("response_handling_failed", %{error: err}, level: :error)

      {:noreply, state}
  end

  # Most response handlers return the updated state; the era-detection ones may
  # also stop the client (a fallback whose initialize send failed), so the
  # reduce is stop-aware.
  defp handle_response_messages(messages, state) do
    messages
    |> Enum.reduce_while(state, fn message, acc ->
      case handle_message(message, acc) do
        {:noreply, state} -> {:cont, state}
        {:stop, reason, state} -> {:halt, {:stopped, reason, state}}
        state -> {:cont, state}
      end
    end)
    |> case do
      {:stopped, reason, state} -> {:stop, reason, state}
      state -> {:noreply, state}
    end
  end

  defp parse_response(data, %{transport_parse_state: nil} = state) do
    case Message.decode(data, State.protocol_module(state)) do
      {:ok, messages} -> {:ok, messages, state}
      {:error, _} = error -> error
    end
  end

  defp parse_response(data, %{transport: %{layer: layer}} = state) do
    case layer.parse(data, state.transport_parse_state) do
      {:ok, messages, new_parse_state} ->
        {:ok, messages, %{state | transport_parse_state: new_parse_state}}

      {:error, _} = error ->
        error
    end
  end

  # Server request handling

  defp handle_server_request(%{"method" => "roots/list", "id" => id}, state) do
    roots = State.list_roots(state)
    roots_result = %{"roots" => roots}
    roots_count = Enum.count(roots)

    with {:ok, response_data} <-
           Message.encode_response(%{"result" => roots_result}, id),
         :ok <- send_to_transport(state.transport, response_data, timeout: state.timeout) do
      Logging.client_event("roots_list_request", %{id: id, roots_count: roots_count})

      Telemetry.execute(
        Telemetry.event_client_roots(),
        %{system_time: System.system_time()},
        %{action: :list, count: roots_count, request_id: id}
      )

      {:noreply, state}
    else
      err ->
        Logging.client_event("roots_list_error", %{id: id, error: err}, level: :error)

        Telemetry.execute(
          Telemetry.event_client_error(),
          %{system_time: System.system_time()},
          %{method: "roots/list", request_id: id, error: err}
        )

        {:noreply, state}
    end
  end

  defp handle_server_request(%{"method" => "ping", "id" => id}, state) do
    with {:ok, response_data} <- Message.encode_response(%{"result" => %{}}, id),
         :ok <- send_to_transport(state.transport, response_data, timeout: state.timeout) do
      {:noreply, state}
    else
      err ->
        Logging.client_event("ping_response_error", %{id: id, error: err}, level: :error)

        Telemetry.execute(
          Telemetry.event_client_error(),
          %{system_time: System.system_time()},
          %{method: "ping", request_id: id, error: err}
        )

        {:noreply, state}
    end
  end

  defp handle_server_request(%{"method" => "sampling/createMessage"} = request, state) do
    {:noreply, Sampling.handle_request(request, state)}
  end

  defp handle_server_request(%{"method" => "elicitation/create"} = request, state) do
    {:noreply, Elicitation.handle_request(request, state)}
  end

  @impl true
  def handle_info({:request_timeout, request_id}, state) do
    case State.handle_request_timeout(state, request_id) do
      {nil, state} ->
        {:noreply, state}

      {%{method: "server/discover"}, updated_state} ->
        # a probe that never completed is an initialize fallback; the popped
        # request already got its reply to the fake `from`, as initialize does
        fallback_to_initialize(updated_state)

      {request, updated_state} ->
        elapsed_ms = Request.elapsed_time(request)

        error =
          Error.transport(:request_timeout, %{
            message: "Request timed out after #{elapsed_ms}ms"
          })

        GenServer.reply(request.from, {:error, error})

        _ = send_cancellation(updated_state, request_id, "timeout")

        {:noreply, updated_state}
    end
  end

  # A reply to a handshake request's fake `from` (`{self(), make_ref()}`): the
  # initialize and probe flows own their outcomes through ready waiters and
  # fallbacks, so nobody awaits the reply and it is dropped here.
  @impl true
  def handle_info({ref, _reply}, state) when is_reference(ref) do
    {:noreply, state}
  end

  @impl true
  def terminate(reason, %{client_info: %{"name" => name}} = state) do
    Logging.client_event("terminating", %{
      name: name,
      reason: reason
    })

    pending_requests = State.list_pending_requests(state)
    pending_count = length(pending_requests)

    if pending_count > 0 do
      Logging.client_event("pending_requests", %{
        count: pending_count
      })
    end

    Telemetry.execute(
      Telemetry.event_client_terminate(),
      %{system_time: System.system_time()},
      %{
        client_name: name,
        reason: reason,
        pending_requests: pending_count
      }
    )

    for request <- pending_requests do
      error =
        Error.transport(:request_cancelled, %{
          message: "Request cancelled by client",
          reason: "client closed"
        })

      GenServer.reply(request.from, {:error, error})

      send_notification(state, "notifications/cancelled", %{
        "requestId" => request.id,
        "reason" => "client closed"
      })
    end

    for waiter <- state.ready_waiters do
      GenServer.reply(waiter, {:error, Error.transport(:client_terminated, %{reason: reason})})
    end

    Cache.cleanup(state.client_info["name"])

    state.transport.layer.shutdown(state.transport.name)
  end

  # Era detection helpers

  # The probe runs as a tracked request like `initialize`, with a fake `from`:
  # its outcome is owned by the detection flow, not by a caller.
  defp send_discover_probe(state, version) do
    meta = Stateless.request_meta(version, state.capabilities, state.client_info)
    # the probe carries no progress token
    params = Stateless.build_params(meta, %{}, nil)

    operation = Operation.new(%{method: "server/discover", params: params, timeout: state.timeout})

    {request_id, updated_state} = State.add_request_from_operation(state, operation, {self(), make_ref()})

    with {:ok, request_data} <- encode_request(updated_state, "server/discover", params, request_id),
         :ok <- send_to_transport(updated_state.transport, request_data, timeout: operation.timeout) do
      {:noreply, State.update_era(updated_state, :connecting)}
    else
      {:error, %Error{data: %{original_reason: {:authorization_required, _challenge}}} = error} ->
        {_request, state} = State.remove_request(updated_state, request_id)
        Enum.each(state.ready_waiters, &GenServer.reply(&1, {:error, error}))
        {:noreply, %{state | initialization_error: error, ready_waiters: []}}

      {:error, %Error{data: %{original_reason: reason}}} ->
        handle_probe_send_failure(state, request_id, reason)
    end
  end

  # Every probe send failure is an initialize fallback (D6), except when the
  # server did answer with a JSON-RPC error body over HTTP: the anubis
  # stateless binding answers -32022 with HTTP 400 and -32601 with 404, so the
  # body is classified exactly like a 2xx error response.
  defp handle_probe_send_failure(state, request_id, {:http_error, _status, body}) do
    {_request, state} = State.remove_request(state, request_id)

    case JSON.decode(body) do
      {:ok, %{"error" => json_error}} -> process_discover_error(json_error, state)
      _other -> fallback_to_initialize(state)
    end
  end

  defp handle_probe_send_failure(state, request_id, _reason) do
    {_request, state} = State.remove_request(state, request_id)
    fallback_to_initialize(state)
  end

  defp process_discover_result(result, state) do
    case Stateless.classify_probe_result(result) do
      {:stateless, supported, capabilities, server_info} ->
        case Stateless.negotiate(Stateless.probe_version(state.protocol_version), supported) do
          {:ok, version} ->
            state =
              state
              |> State.update_era(:stateless)
              |> State.update_protocol_version(version)
              |> State.update_server_info(capabilities, server_info)

            Logging.client_event("era_detected", %{era: :stateless, protocol_version: version})

            Enum.each(state.ready_waiters, &GenServer.reply(&1, :ok))
            %{state | initialization_error: nil, ready_waiters: []}

          :error ->
            # the server answered discover but lists no version we know: uniform fallback
            fallback_to_initialize(state)
        end

      :fallback ->
        fallback_to_initialize(state)
    end
  end

  # A server can answer -32022 while advertising a version it then keeps
  # rejecting; without a bound that would re-probe forever. One re-probe is
  # enough to honour the advertised list, then it falls back to initialize.
  defp process_discover_error(json_error, %{discover_probe_retries: retries} = state) do
    case Stateless.classify_probe_error(json_error) do
      {:retry, supported} when retries < 1 ->
        case Stateless.negotiate(Stateless.probe_version(state.protocol_version), supported) do
          {:ok, version} -> send_discover_probe(%{state | discover_probe_retries: retries + 1}, version)
          :error -> fallback_to_initialize(state)
        end

      _ ->
        fallback_to_initialize(state)
    end
  end

  # Runs the legacy `initialize` handshake, whatever brought us here: a forced
  # `:initialize` cast, a probe the server did not answer statelessly, or a
  # probe that never completed. The proposal is the configured version when it
  # is legacy; a stateless version is not a legal initialize proposal, so the
  # newest legacy version is proposed instead, with a warning.
  defp fallback_to_initialize(state) do
    proposal = Stateless.legacy_proposal(state.protocol_version)

    if proposal != state.protocol_version do
      Logging.client_event("legacy_proposal_substituted", %{configured: state.protocol_version, proposal: proposal},
        level: :warning
      )
    end

    Logging.client_event("handshake", "Making initial client <> server handshake")

    params = %{
      "protocolVersion" => proposal,
      "capabilities" => state.capabilities,
      "clientInfo" => state.client_info
    }

    operation =
      Operation.new(%{
        method: "initialize",
        params: params,
        timeout: state.timeout
      })

    {request_id, updated_state} =
      State.add_request_from_operation(state, operation, {self(), make_ref()})

    with {:ok, request_data} <- encode_request(state, "initialize", params, request_id),
         :ok <- send_to_transport(state.transport, request_data, timeout: operation.timeout) do
      {:noreply, State.update_era(updated_state, :connecting)}
    else
      {:error, %Error{data: %{original_reason: {:authorization_required, _challenge}}} = error} ->
        {_request, state} = State.remove_request(updated_state, request_id)
        Enum.each(state.ready_waiters, &GenServer.reply(&1, {:error, error}))
        {:noreply, %{state | initialization_error: error, ready_waiters: []}}

      err ->
        {:stop, err, state}
    end
  end

  # Message handling

  defp handle_message(message, state) do
    cond do
      Message.is_error(message) ->
        Logging.message("incoming", "error", message["id"], message)
        handle_error_response(message, message["id"], state)

      Message.is_response(message) ->
        Logging.message("incoming", "response", message["id"], message)
        handle_success_response(message, message["id"], state)

      Message.is_notification(message) ->
        Logging.message("incoming", "notification", nil, message)
        Handlers.handle_notification(message, state)

      Message.is_request(message) ->
        Logging.message("incoming", "request", message["id"], message)
        {_, state} = handle_server_request(message, state)
        state

      true ->
        state
    end
  end

  # Response handling

  defp handle_error_response(%{"error" => json_error, "id" => id}, id, state) do
    case State.remove_request(state, id) do
      {nil, state} ->
        log_unknown_error_response(id, json_error)
        state

      {%{method: "server/discover"}, updated_state} ->
        process_discover_error(json_error, updated_state)

      {%{method: "initialize"} = request, updated_state} ->
        process_initialization_error(request, json_error, updated_state)

      {request, updated_state} ->
        process_error_response(request, json_error, id, updated_state)
    end
  end

  defp log_unknown_error_response(id, json_error) do
    Logging.client_event("unknown_error_response", %{
      id: id,
      code: json_error["code"],
      message: json_error["message"]
    })
  end

  # An UnsupportedProtocolVersion error on a stateless request is an admission
  # rejection: the server never executed the request, so re-sending it with a
  # version the error lists cannot double a side effect. The cached version is
  # updated and the original request is re-sent once, on the same id and timer.
  defp process_error_response(
         %{negotiation_retries: 0} = request,
         %{"code" => -32_022} = json_error,
         id,
         %{era: :stateless} = state
       ) do
    supported = List.wrap(get_in(json_error, ["data", "supported"]))

    case Stateless.negotiate(nil, supported) do
      {:ok, version} when version != state.protocol_version ->
        state = State.update_protocol_version(state, version)

        params = put_in(request.params, ["_meta", @protocol_version_key], version)
        request = %{request | params: params, negotiation_retries: 1}

        updated = %{state | pending_requests: Map.put(state.pending_requests, id, request)}

        with {:ok, data} <- encode_request(updated, request.method, params, id),
             :ok <- send_to_transport(updated.transport, data, timeout: state.timeout) do
          {:noreply, updated}
        else
          err ->
            GenServer.reply(request.from, err)
            {:noreply, state}
        end

      _other ->
        # the same version rejected again, an empty intersection, or malformed
        # data: surface the error, no retry
        surface_request_error(request, json_error, state)
    end
  end

  defp process_error_response(request, json_error, _id, state) do
    surface_request_error(request, json_error, state)
  end

  defp surface_request_error(request, json_error, state) do
    error = Error.from_json_rpc(json_error)
    elapsed_ms = Request.elapsed_time(request)

    log_error_response(request, request.id, elapsed_ms, json_error)
    GenServer.reply(request.from, {:error, error})

    state
  end

  defp process_initialization_error(request, json_error, state) do
    error = Error.from_json_rpc(json_error)

    log_error_response(request, request.id, Request.elapsed_time(request), json_error)
    Logging.client_event("initialization_failed", %{error: error}, level: :warning)

    Enum.each(state.ready_waiters, &GenServer.reply(&1, {:error, error}))

    # a failed initialize leaves detection open again: a later `:connect` cast
    # (transport restart, user retry) re-runs it
    state
    |> State.update_era(:detecting)
    |> then(&%{&1 | initialization_error: error, ready_waiters: []})
  end

  defp log_error_response(request, id, elapsed_ms, error) do
    Logging.client_event("error_response", %{
      id: id,
      method: request.method
    })

    meta =
      if is_map(error),
        do: %{error_code: error["code"], error_message: error["message"]},
        else: %{errors: Enum.map(error, &Peri.Error.error_to_map/1)}

    Telemetry.execute(
      Telemetry.event_client_error(),
      %{duration: elapsed_ms, system_time: System.system_time()},
      Map.merge(%{id: id, method: request.method}, meta)
    )
  end

  defp handle_success_response(%{"id" => id, "result" => result}, id, state) do
    case State.remove_request(state, id) do
      {nil, state} ->
        Logging.client_event("unknown_response", %{id: id})
        state

      {%{method: "server/discover"}, updated_state} ->
        process_discover_result(result, updated_state)

      {%{method: "initialize"}, updated_state} ->
        process_initialization_response(result, updated_state)

      {request, state} ->
        process_successful_response(request, result, id, state)
    end
  end

  defp process_initialization_response(result, state) do
    case validate_initialization_result(result, state) do
      {:ok, protocol_version, server_info, capabilities} ->
        state =
          state
          |> State.update_era(:legacy)
          |> State.update_server_info(capabilities, server_info)
          |> State.update_protocol_version(protocol_version)

        Logging.client_event("initialized", %{
          server_info: server_info,
          capabilities: capabilities,
          protocol_version: state.protocol_version
        })

        :ok = send_notification(state, "notifications/initialized")

        Enum.each(state.ready_waiters, &GenServer.reply(&1, :ok))
        %{state | initialization_error: nil, ready_waiters: []}

      {:error, %Error{} = error} ->
        Logging.client_event("initialization_failed", %{error: error}, level: :warning)

        Enum.each(state.ready_waiters, &GenServer.reply(&1, {:error, error}))

        state
        |> State.update_era(:detecting)
        |> then(&%{&1 | initialization_error: error, ready_waiters: []})
    end
  end

  defp validate_initialization_result(
         %{
           "protocolVersion" => protocol_version,
           "capabilities" => capabilities,
           "serverInfo" => %{"name" => name, "version" => server_version} = server_info
         },
         state
       )
       when is_binary(protocol_version) and is_map(capabilities) and is_binary(name) and is_binary(server_version) do
    with :ok <- Protocol.validate_version(protocol_version),
         :ok <- Protocol.validate_transport(protocol_version, state.transport.layer) do
      {:ok, protocol_version, server_info, capabilities}
    end
  end

  defp validate_initialization_result(_result, _state) do
    {:error,
     Error.protocol(:invalid_request, %{
       message: "Initialization result must include a protocol version, capabilities, and server information"
     })}
  end

  defp process_successful_response(%{method: "tools/call"} = request, result, id, state) do
    response = Response.from_json_rpc(%{"result" => result, "id" => id})
    response = %{response | method: request.method}
    elapsed_ms = Request.elapsed_time(request)

    client = state.client_info["name"]
    structured = result["structuredContent"]
    tool = request.params["name"]
    validator = Cache.get_tool_validator(client, tool)

    if is_map(structured) and is_function(validator, 1) do
      case validator.(structured) do
        {:ok, _} ->
          GenServer.reply(request.from, {:ok, response})

        {:error, errors} ->
          log_error_response(request, id, elapsed_ms, errors)

          GenServer.reply(
            request.from,
            {:error,
             Error.protocol(:parse_error, %{
               errors: errors,
               tool: tool,
               request_id: request.id,
               request_params: request.params,
               request_method: request.method
             })}
          )
      end
    else
      log_success_response(request, id, elapsed_ms)
      GenServer.reply(request.from, {:ok, response})
    end

    state
  end

  defp process_successful_response(request, result, id, state) do
    response = Response.from_json_rpc(%{"result" => result, "id" => id})
    response = %{response | method: request.method}
    elapsed_ms = Request.elapsed_time(request)

    log_success_response(request, id, elapsed_ms)

    method = request.method
    from = request.from

    if method == "tools/list" do
      tools = response.result["tools"]
      client = state.client_info["name"]
      Cache.clear_tool_validators(client)
      Cache.put_tool_validators(client, tools)
    end

    if method == "ping",
      do: GenServer.reply(from, :pong),
      else: GenServer.reply(from, {:ok, response})

    state
  end

  defp log_success_response(request, id, elapsed_ms) do
    Logging.client_event("success_response", %{id: id, method: request.method})

    Telemetry.execute(
      Telemetry.event_client_response(),
      %{duration: elapsed_ms, system_time: System.system_time()},
      %{
        id: id,
        method: request.method,
        status: :success
      }
    )
  end

  # Helper functions

  defp encode_request(state, method, params, request_id) do
    request = %{"method" => method, "params" => params}
    Logging.message("outgoing", "request", request_id, request)
    schema = Message.request_schema(protocol_module_for(state, params))
    Message.encode_request(request, request_id, schema)
  end

  # The stateless era carries the era _meta (negotiated version, capabilities
  # and, when complete, the client identity) on every request, with the
  # progress token sharing that _meta. The params are stored built on the
  # request so a mid-operation version renegotiation can rewrite _meta without
  # rebuilding progress options. The legacy era sends today's params.
  defp build_operation_params(%{era: :stateless} = state, %Operation{} = operation) do
    meta = Stateless.request_meta(state.protocol_version, state.capabilities, state.client_info)
    Stateless.build_params(meta, operation.params, operation.progress_opts)
  end

  defp build_operation_params(_state, %Operation{} = operation) do
    State.add_progress_token_to_params(operation.params, operation.progress_opts)
  end

  defp protocol_module_for(state, %{"_meta" => %{@protocol_version_key => version}}) when is_binary(version) do
    case Protocol.get_module(version) do
      {:ok, module} -> module
      :error -> State.protocol_module(state)
    end
  end

  defp protocol_module_for(state, _params), do: State.protocol_module(state)

  defp encode_notification(state, method, params) do
    notification = %{"method" => method, "params" => params}
    Logging.message("outgoing", "notification", nil, notification)
    Message.encode_notification(notification, Message.notification_schema(State.protocol_module(state)))
  end

  defp send_cancellation(state, request_id, reason) do
    params = %{
      "requestId" => request_id,
      "reason" => reason
    }

    send_notification(state, "notifications/cancelled", params)
  end

  defp send_to_transport(transport, data, opts) do
    with {:error, reason} <- transport.layer.send_message(transport.name, data, opts) do
      {:error, Error.transport(:send_failure, %{original_reason: reason})}
    end
  end

  defp send_notification(state, method, params \\ %{}) do
    with {:ok, notification_data} <- encode_notification(state, method, params) do
      send_to_transport(state.transport, notification_data, timeout: state.timeout)
    end
  end

  defp send_roots_list_changed_notification(state) do
    Logging.client_event("sending_roots_list_changed", nil)
    send_notification(state, "notifications/roots/list_changed")
  end
end
