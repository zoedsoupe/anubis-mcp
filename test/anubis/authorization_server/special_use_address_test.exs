defmodule Anubis.AuthorizationServer.SpecialUseAddressTest do
  use ExUnit.Case, async: true

  alias Anubis.AuthorizationServer.SpecialUseAddress

  doctest SpecialUseAddress

  defp ip(string) do
    {:ok, address} = :inet.parse_strict_address(String.to_charlist(string))
    address
  end

  @special_use ~w[
    0.0.0.0 10.1.2.3 100.64.0.1 127.0.0.1 127.255.255.254 169.254.169.254 172.16.0.1
    172.31.255.255 192.0.0.8 192.0.2.1 192.88.99.1 192.168.1.1 198.18.0.1 198.51.100.7
    203.0.113.9 224.0.0.1 239.255.255.250 240.0.0.1 255.255.255.255
    :: ::1 ::ffff:8.8.8.8 ::ffff:127.0.0.1 64:ff9b::7f00:1 64:ff9b::a00:1 64:ff9b:1::1
    100::1 2001::1 2001:db8::1 2002:808:808::1 3fff::1 fc00::1 fd12:3456::1 fe80::1
    fec0::1 ff02::1
  ]

  @global ~w[
    1.1.1.1 8.8.8.8 93.184.215.14 172.32.0.1 192.169.0.1 100.128.0.1
    2606:4700:4700::1111 2a00:1450:4001::200e 64:ff9b::808:808
  ]

  for address <- @special_use do
    test "#{address} is special-use" do
      assert SpecialUseAddress.special_use?(ip(unquote(address)))
    end
  end

  for address <- @global do
    test "#{address} is not special-use" do
      refute SpecialUseAddress.special_use?(ip(unquote(address)))
    end
  end

  test "loopback?/1" do
    assert SpecialUseAddress.loopback?(ip("127.0.0.1"))
    assert SpecialUseAddress.loopback?(ip("127.1.2.3"))
    assert SpecialUseAddress.loopback?(ip("::1"))
    refute SpecialUseAddress.loopback?(ip("10.0.0.1"))
    refute SpecialUseAddress.loopback?(ip("::ffff:127.0.0.1"))
  end
end
