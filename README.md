# Anubis MCP

[![hex.pm](https://img.shields.io/hexpm/v/anubis_mcp.svg)](https://hex.pm/packages/anubis_mcp)
[![docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/anubis_mcp)
[![ci](https://github.com/zoedsoupe/anubis-mcp/actions/workflows/ci.yml/badge.svg)](https://github.com/zoedsoupe/anubis-mcp/actions/workflows/ci.yml)
[![Hex Downloads](https://img.shields.io/hexpm/dt/anubis_mcp)](https://hex.pm/packages/anubis_mcp)

A high-performance Model Context Protocol (MCP) implementation in Elixir.

## Overview

Anubis MCP is an Elixir SDK for the [Model Context Protocol](https://modelcontextprotocol.io/), with client and server implementations built on OTP supervision and fault tolerance.

## Installation

```elixir
def deps do
  [
    {:anubis_mcp, "~> 2.3.0"}  # x-release-please-version
  ]
end
```

## Recognized MCP versions

| anubis_mcp | Release status | MCP spec versions |
|------------|----------------|-------------------|
| 1.x        | Maintenance    | 2024-11-05, 2025-03-26, 2025-06-18, 2025-11-25 |
| 2.x        | Active         | 2025-03-26, 2025-06-18, 2025-11-25, 2026-07-28 |

Recognizing and negotiating a protocol revision does not mean that every optional client and server capability is implemented. See [Protocol support](pages/protocol-support.md) for behavioral coverage, known gaps, and conformance-test status.

Breaking changes in 2.0:

- Support for spec version 2024-11-05 was dropped; 2025-03-26 is the new floor.
- The HTTP+SSE transports (`{:sse, ...}` on the client, `Anubis.Server.Transport.SSE` on the server) were removed, following their deprecation upstream. Use Streamable HTTP (`{:streamable_http, ...}`) instead.

## Deprecation policy

Mirroring the upstream MCP specification:

- **Deprecated** features keep working for at least one minor release cycle and ship with a documented migration path.
- **Removed** features are deleted only in major releases. Dropping a spec version is always a major bump.

## Quick Start

### Server

```elixir
# Define a tool as a Component (compile-time registration)
defmodule MyApp.Echo do
  @moduledoc "Echoes everything the user says to the LLM"

  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response

  schema do
    field :text, :string, required: true, max_length: 150, description: "the text to be echoed"
  end

  @impl true
  def execute(%{text: text}, frame) do
    {:reply, Response.text(Response.tool(), text), frame}
  end
end

defmodule MyApp.MCPServer do
  use Anubis.Server,
    name: "My Server",
    version: "1.0.0",
    capabilities: [:tools]

  # Static component registration — dispatches to MyApp.Echo.execute/2
  component MyApp.Echo

  @impl true
  def init(_client_info, frame) do
    # You can also register tools dynamically at runtime via the Frame:
    # frame = register_tool(frame, "dynamic_tool", description: "...", input_schema: %{...})
    {:ok, frame}
  end
end

# Add to your application supervisor
children = [
  {MyApp.MCPServer, transport: :streamable_http}
]

# Add to your Phoenix router (if using HTTP)
forward "/mcp", Anubis.Server.Transport.StreamableHTTP.Plug, server: MyApp.MCPServer

# Or if using only Plug router
forward "/mcp", to: Anubis.Server.Transport.StreamableHTTP.Plug, init_opts: [server: MyApp.MCPServer]
```

Now you can achieve your MCP server on `http://localhost:<port>/mcp`

### Client

```elixir
# Add to your application supervisor
children = [
  {Anubis.Client,
   name: MyApp.MCPClient,
   transport: {:streamable_http, base_url: "http://localhost:4000"},
   client_info: %{"name" => "MyApp", "version" => "1.0.0"},
   protocol_version: "2025-06-18"}
]

# Use the client
{:ok, result} = Anubis.Client.call_tool(MyApp.MCPClient, "echo", %{text: "this will be echoed!"})
```

## Why Anubis?

Named after Anubis, the Egyptian god of the underworld and guide to the afterlife, this library helps navigate the boundaries between Large Language Models and external tools. Much like how Anubis guided souls through transitions, this SDK guides data through the liminal space between AI and external systems.

The name also carries personal significance - after my journey through the corporate underworld ended unexpectedly, this project was reborn from the ashes of its predecessor, ready to guide developers through their own MCP adventures. Sometimes you need a deity of transitions to help you... transition. 🏳️‍⚧️

## Sponsors

### Bronze Sponsors

<p align="center">
  <a href="https://www.coderabbit.ai/?utm_source=oss&utm_medium=github&utm_campaign=zoedsoupe">
    <img src="https://avatars.githubusercontent.com/u/132028505?s=200&v=4" alt="CodeRabbit" width="80" height="80" />
    <br />
    <sub><b>CodeRabbit</b></sub>
  </a>
</p>

### Backers & Supporters

<p align="center">
  <a href="https://github.com/sponsors/zoedsoupe">
    <img src="https://raw.githubusercontent.com/zoedsoupe/zoedsoupe/master/sponsorkit/sponsors.community.svg" alt="Sponsors" />
  </a>
</p>

## Documentation

For detailed guides and examples, visit the [official documentation](https://hexdocs.pm/anubis_mcp).

## Examples

We have build some elixir implementation examples using `plug` based and `phoenix` apps:

1. [upcase-server](/examples/upcase/README.md): `plug` based MCP server using streamable_http
2. [echo-elixir](/examples/echo-elixir/README.md): `phoenix` based MCP server using streamable_http
3. [ascii-server](/examples/ascii/README.md): `phoenix_live_view` based MCP server using streamable_http and UI

## License

LGPL-v3 License. See [LICENSE](./LICENSE) for details.
