defmodule ReactiveProxyWeb.Plugs.PutCspHeaders do
  @moduledoc """
  Plug to set Content-Security-Policy headers for protecting against XSS attacks.

  This plug sets a strict CSP policy that allows LiveView functionality (websockets,
  inline scripts/styles) while blocking most XSS attack vectors.

  For production, consider:
  - Using nonces instead of 'unsafe-inline' for scripts and styles
  - Removing 'unsafe-eval' if not needed
  - Restricting img-src and font-src to specific domains
  """

  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    csp_policy =
      "default-src 'self'; " <>
        "script-src 'self' 'unsafe-inline' 'unsafe-eval'; " <>
        "style-src 'self' 'unsafe-inline'; " <>
        "img-src 'self' data: https:; " <>
        "font-src 'self' data:; " <>
        "connect-src 'self' ws: wss:; " <>
        "frame-ancestors 'none'; " <>
        "base-uri 'self'; " <>
        "form-action 'self'"

    put_resp_header(conn, "content-security-policy", csp_policy)
  end
end
