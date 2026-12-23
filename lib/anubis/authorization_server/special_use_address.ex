defmodule Anubis.AuthorizationServer.SpecialUseAddress do
  @moduledoc """
  Classifies IP addresses an authorization server must not fetch from.

  The Client ID Metadata Document draft forbids fetching a document, or any URL
  it contains, from a special-use address (RFC 6890). This module covers the
  IANA IPv4 and IPv6 special-purpose registries, and treats every block that is
  not globally reachable as special-use: private, loopback, link-local, shared
  address space, documentation, benchmarking, multicast, reserved and the like.

  IPv6 addresses that embed an IPv4 address through IPv4-mapping (`::ffff:0:0/96`)
  or 6to4 (`2002::/16`) are always special-use. NAT64 addresses (`64:ff9b::/96`)
  are special-use when the embedded IPv4 address is.
  """

  import Bitwise

  @type address :: :inet.ip_address()

  @ipv4_blocks [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 31, 196, 0}, 24},
    {{192, 52, 193, 0}, 24},
    {{192, 88, 99, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{192, 175, 48, 0}, 24},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]

  @ipv6_blocks [
    {{0, 0, 0, 0, 0, 0, 0, 0}, 128},
    {{0, 0, 0, 0, 0, 0, 0, 1}, 128},
    {{0, 0, 0, 0, 0, 0xFFFF, 0, 0}, 96},
    {{0x64, 0xFF9B, 1, 0, 0, 0, 0, 0}, 48},
    {{0x100, 0, 0, 0, 0, 0, 0, 0}, 64},
    {{0x2001, 0, 0, 0, 0, 0, 0, 0}, 23},
    {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 0}, 32},
    {{0x2002, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0x3FFF, 0, 0, 0, 0, 0, 0, 0}, 20},
    {{0x5F00, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFEC0, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @nat64 {{0x64, 0xFF9B, 0, 0, 0, 0, 0, 0}, 96}

  @doc """
  Returns whether `address` is a special-use address.

      iex> Anubis.AuthorizationServer.SpecialUseAddress.special_use?({10, 0, 0, 1})
      true

      iex> Anubis.AuthorizationServer.SpecialUseAddress.special_use?({93, 184, 215, 14})
      false
  """
  @spec special_use?(address()) :: boolean()
  def special_use?({_, _, _, _} = address), do: Enum.any?(@ipv4_blocks, &in_block?(address, &1))

  def special_use?({_, _, _, _, _, _, a, b} = address) do
    if in_block?(address, @nat64) do
      special_use?({a >>> 8, a &&& 0xFF, b >>> 8, b &&& 0xFF})
    else
      Enum.any?(@ipv6_blocks, &in_block?(address, &1))
    end
  end

  @doc """
  Returns whether `address` is a loopback address (`127.0.0.0/8` or `::1`).
  """
  @spec loopback?(address()) :: boolean()
  def loopback?({127, _, _, _}), do: true
  def loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def loopback?(_address), do: false

  defp in_block?(address, {network, prefix}) when tuple_size(address) == tuple_size(network) do
    bits = tuple_size(address) * if(tuple_size(address) == 4, do: 8, else: 16)
    shift = bits - prefix
    to_integer(address) >>> shift == to_integer(network) >>> shift
  end

  defp in_block?(_address, _block), do: false

  defp to_integer({_, _, _, _} = address), do: address |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< 8 ||| &1))
  defp to_integer(address), do: address |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< 16 ||| &1))
end
