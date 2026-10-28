defmodule AlterneraProxy.Proxy.Streaming.SelfLoopGuard do
  @moduledoc """
  Detects an upstream target that points back at one of THIS proxy's own
  listeners — a misconfigured/hostile `fixed_upstream` (reverse) or client
  target (forward) that would recurse into the proxy instead of reaching a real
  origin. Shared by `H1Connection` and `H2Connector` so the two forwarding
  paths can't drift.

  Two listener classes, matched differently on purpose:

    * **Forward proxy port** (`:proxy` `:port`, default 8888) — a dedicated port
      no legitimate upstream uses, so a port-only match is enough (regardless of
      host). This preserves the existing behavior: an allowlisted
      `host:proxy_port` would otherwise recurse into the proxy's own listener.

    * **Reverse ingress ports** (`:reverse_proxy` `:tls_port`/`:http_port`,
      default 8443/8080) — these are COMMON upstream ports, so a port-only match
      would wrongly block legitimate reverse sites fronting some external service
      on 8080/8443. They count as a self-loop ONLY when the host is loopback:
      i.e. the target is this instance's own bound listener (no other local
      process can also be bound to that port), never an external service that
      merely happens to use 8080/8443. This matters especially for reverse-mode
      dials where the allowlist admits loopback, since the SSRF guard then lets
      a loopback upstream through (see `SsrfProtection.resolve_reverse_upstream/3`).
  """

  # Literal loopback hosts. Matched case-insensitively (see loopback?/1).
  # NOTE: this is a string check, not a resolver — a DNS name that merely
  # *resolves* to loopback (e.g. an *.nip.io-style host) is not caught here.
  # `fixed_upstream` is operator-configured (not client-controlled) so the
  # realistic case this defends against is a literal loopback/typo; full
  # resolution per-dial is intentionally avoided on the hot path.
  @loopback ~w(127.0.0.1 ::1 localhost 0.0.0.0)

  @doc """
  Returns `true` if `{host, port}` targets one of this proxy's own listeners.
  """
  @spec points_to_self?(binary() | charlist() | nil, term()) :: boolean()
  def points_to_self?(host, port) when is_integer(port) do
    proxy_config = Application.get_env(:alternera_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])
    reverse_config = Application.get_env(:alternera_proxy, :reverse_proxy, [])

    forward_port = Keyword.get(proxy_config, :port, Keyword.get(proxy_defaults, :port, 8888))

    reverse_ports = [
      Keyword.get(reverse_config, :tls_port, 8443),
      Keyword.get(reverse_config, :http_port, 8080)
    ]

    cond do
      port == forward_port -> true
      port in reverse_ports and loopback?(host) -> true
      true -> false
    end
  end

  def points_to_self?(_host, _port), do: false

  defp loopback?(host) do
    h = host |> to_string() |> String.downcase()
    h in @loopback or String.starts_with?(h, "127.")
  end
end
