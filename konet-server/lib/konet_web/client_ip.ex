defmodule KonetWeb.ClientIP do
  @moduledoc """
  The client's IP address, the key of the per-IP limits (connections, Studio
  logins).

  Behind a reverse proxy every request carries the proxy's IP, which turns a
  per-IP limit into a single global budget: the deployment rate-limits itself.
  `X-Forwarded-For` is the only way to see the real client, but trusting it
  unconditionally is worse than not reading it at all: anyone could then spoof
  an IP and get their own private budget. So it is honoured only when the
  operator asserts there is a proxy in front (`KONET_TRUST_PROXY_HEADERS=true`).

  Which entry is the client is decided from the right, not the left. A proxy
  that appends (Nginx with `$proxy_add_x_forwarded_for`, most load balancers)
  keeps whatever the client sent at the front: the leftmost entry is then chosen
  by the client. The entries a trusted proxy wrote are the last ones, one per
  hop, so the client is the entry `KONET_TRUSTED_PROXY_HOPS` from the end (1 by
  default: one proxy in front). A proxy that replaces the header leaves a single
  entry, which this reads just the same.
  """

  @doc "From a socket's connect_info (needs `:peer_data` and `:x_headers`)."
  def from_connect_info(connect_info) do
    headers = Map.get(connect_info, :x_headers) || []
    peer = get_in(connect_info, [:peer_data, :address])
    resolve(headers, peer)
  end

  @doc "From a Plug connection."
  def from_conn(%Plug.Conn{req_headers: headers, remote_ip: remote_ip}),
    do: resolve(headers, remote_ip)

  defp resolve(headers, peer) do
    forwarded = if trust_proxy_headers?(), do: forwarded_ip(headers)
    forwarded || format(peer)
  end

  defp forwarded_ip(headers) do
    chain =
      headers
      |> Enum.flat_map(fn
        {"x-forwarded-for", value} -> String.split(value, ",")
        _ -> []
      end)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case chain do
      [] -> nil
      _ -> Enum.at(chain, max(length(chain) - trusted_hops(), 0))
    end
  end

  defp format(nil), do: "unknown"
  defp format(address), do: address |> :inet.ntoa() |> to_string()

  defp trust_proxy_headers?,
    do: Application.get_env(:konet, :trust_proxy_headers, false) == true

  defp trusted_hops do
    case Application.get_env(:konet, :trusted_proxy_hops, 1) do
      hops when is_integer(hops) and hops >= 1 -> hops
      _ -> 1
    end
  end
end
