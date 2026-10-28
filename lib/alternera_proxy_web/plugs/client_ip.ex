defmodule AlterneraProxyWeb.Plugs.ClientIp do
  @moduledoc """
  Rewrites `conn.remote_ip` from `X-Forwarded-For`, but only for requests that
  arrived through a proxy the operator named (`WEB_TRUSTED_PROXIES`). The
  rules, and why they read the header from the right, are
  `AlterneraProxy.TrustedProxies`'; with no trusted proxy configured the plug
  returns at once and `conn.remote_ip` stays the peer address.
  """

  @behaviour Plug

  alias AlterneraProxy.TrustedProxies

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case TrustedProxies.trusted_proxies() do
      [] -> conn
      trusted -> maybe_rewrite(conn, trusted)
    end
  end

  defp maybe_rewrite(conn, trusted) do
    %{
      conn
      | remote_ip:
          TrustedProxies.resolve(
            conn.remote_ip,
            Plug.Conn.get_req_header(conn, "x-forwarded-for"),
            trusted
          )
    }
  end
end
