defmodule KonetWeb.ClientIPTest do
  use ExUnit.Case, async: false

  alias KonetWeb.ClientIP

  defp info(forwarded), do: %{peer_data: %{address: {10, 0, 0, 1}}, x_headers: forwarded}

  setup do
    on_exit(fn ->
      Application.put_env(:konet, :trust_proxy_headers, false)
      Application.delete_env(:konet, :trusted_proxy_hops)
    end)
  end

  test "without trust, the header is ignored" do
    Application.put_env(:konet, :trust_proxy_headers, false)
    assert ClientIP.from_connect_info(info([{"x-forwarded-for", "203.0.113.1"}])) == "10.0.0.1"
  end

  # A proxy that appends keeps what the client sent at the front. Reading the
  # leftmost entry, as this used to, let a client pick its own IP and mint
  # itself a budget per forged address.
  test "with trust, a forged entry in front of the proxy's is ignored" do
    Application.put_env(:konet, :trust_proxy_headers, true)

    assert ClientIP.from_connect_info(info([{"x-forwarded-for", "1.2.3.4, 198.51.100.7"}])) ==
             "198.51.100.7"
  end

  test "with trust, a proxy that replaces the header leaves the client alone in it" do
    Application.put_env(:konet, :trust_proxy_headers, true)

    assert ClientIP.from_connect_info(info([{"x-forwarded-for", "198.51.100.7"}])) ==
             "198.51.100.7"
  end

  test "with two trusted proxies, the client is the second entry from the end" do
    Application.put_env(:konet, :trust_proxy_headers, true)
    Application.put_env(:konet, :trusted_proxy_hops, 2)

    chain = "1.2.3.4, 198.51.100.7, 172.16.0.2"
    assert ClientIP.from_connect_info(info([{"x-forwarded-for", chain}])) == "198.51.100.7"
  end

  test "a chain shorter than the hops falls back to its first entry" do
    Application.put_env(:konet, :trust_proxy_headers, true)
    Application.put_env(:konet, :trusted_proxy_hops, 3)

    assert ClientIP.from_connect_info(info([{"x-forwarded-for", "198.51.100.7"}])) ==
             "198.51.100.7"
  end

  test "with trust but no header, the peer address is used" do
    Application.put_env(:konet, :trust_proxy_headers, true)
    assert ClientIP.from_connect_info(info([])) == "10.0.0.1"
  end

  test "a Plug connection is read the same way" do
    Application.put_env(:konet, :trust_proxy_headers, true)

    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:remote_ip, {10, 0, 0, 2})
      |> Plug.Conn.put_req_header("x-forwarded-for", "1.2.3.4, 198.51.100.8")

    assert ClientIP.from_conn(conn) == "198.51.100.8"
  end
end
