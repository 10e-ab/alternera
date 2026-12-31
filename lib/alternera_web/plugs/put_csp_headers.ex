defmodule AlterneraWeb.Plugs.PutCspHeaders do
  @moduledoc """
  Sets the Content-Security-Policy of every browser page.

  Scripts load from our own origin, or inline with the nonce this plug draws
  per request and assigns as `:csp_nonce`. The root layout puts it on its two
  inline scripts and both dashboards read it through `csp_nonce_assign_key`.
  An injected `<script>` or `on*` attribute has no nonce and does not run, so
  the templates use `Phoenix.LiveView.JS` commands, hooks and listeners
  instead of inline handlers.

  Nothing needs `'unsafe-eval'`: Alpine runs on its CSP build, which
  evaluates a directive's dotted path without `new Function`. Styles keep
  `'unsafe-inline'`: templates set `style=` attributes, and a nonce in
  `style-src` would make browsers ignore `'unsafe-inline'`.

  `img-src` takes `blob:` for the preview of an image the page itself holds
  before it uploads it (`<.live_img_preview>`, the assistant's pasted
  pictures): a `blob:` URL is made only by a script of the page, and only
  for the page's own origin. No other host is allowed: a page shows text
  that others wrote (Markdown, diagrams, an API definition's descriptions),
  and a picture in it would tell that host who read it, when and from where.

  `connect-src 'self'` covers LiveView's socket: CSP Level 3 matches `ws:`
  and `wss:` on the page's own host to `'self'`.
  """

  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    nonce = 18 |> :crypto.strong_rand_bytes() |> Base.encode64()

    csp_policy =
      "default-src 'self'; " <>
        "script-src 'self' 'nonce-#{nonce}'; " <>
        "style-src 'self' 'unsafe-inline'; " <>
        "img-src 'self' data: blob:; " <>
        "font-src 'self' data:; " <>
        "connect-src 'self'; " <>
        "frame-ancestors 'none'; " <>
        "base-uri 'self'; " <>
        "form-action 'self'"

    conn
    |> assign(:csp_nonce, nonce)
    |> put_resp_header("content-security-policy", csp_policy)
  end
end
