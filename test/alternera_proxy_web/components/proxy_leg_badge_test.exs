defmodule AlterneraProxyWeb.Components.ProxyLegBadgeTest do
  @moduledoc """
  The monitor must show, in the connection ROW, how the client reached the
  proxy itself (feature 029 secure ingress) — not only in the expanded
  details, where it was the single easiest fact to miss.

  Three states, and the distinction between the first two is the point: a
  client certificate proves an identity, whereas TLS alone only means the
  proxy leg was encrypted. Collapsing them into one badge would hide exactly
  the difference an operator is looking for.

  Note this is about the leg to the PROXY, which is unrelated to the TLS the
  proxy terminates inside a CONNECT tunnel — an ordinary HTTPS exchange on
  the plain port has TLS everywhere and still gets no badge here.

  It lives in its own "Proxy leg" column for that reason. Sharing the TLS
  column rendered "mTLS 1.3", which reads as a version of mTLS and, on a
  connection whose upstream hop was cleartext, implied an encryption level
  that hop never had. Which hop and how strong are separate questions.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.ConnectionComponents

  describe "proxy_leg_badge/1" do
    test "shows mTLS when the client authenticated with a certificate" do
      html =
        render_component(&ConnectionComponents.proxy_leg_badge/1,
          tls_to_proxy: true,
          client_cert_fingerprint: "bea90c1a1e48c06c6f4a4f2d793b702f"
        )

      assert html =~ "mTLS"
      assert html =~ "certificate", "the title must explain what mTLS means here"
    end

    test "shows TLS when the proxy leg is encrypted but no certificate was presented" do
      html =
        render_component(&ConnectionComponents.proxy_leg_badge/1,
          tls_to_proxy: true,
          client_cert_fingerprint: nil
        )

      assert html =~ "TLS"

      refute html =~ "mTLS",
             "password/IP auth over the TLS leg must not claim a client certificate"
    end

    test "says plain for a cleartext proxy leg rather than leaving a blank cell" do
      html =
        render_component(&ConnectionComponents.proxy_leg_badge/1,
          tls_to_proxy: false,
          client_cert_fingerprint: nil
        )

      assert html =~ "plain",
             "an empty cell reads as missing data, not as 'this one was cleartext'"

      assert html =~ "cleartext", "the title must say plainly what happened"

      assert html =~ "CONNECT",
             "the title must explain why an HTTPS row can still read plain here"
    end

    test "says plain when the field is absent entirely" do
      # Live-pushed rows and pre-029 records can lack the key; bracket access
      # yields nil, and the honest answer is still "not TLS to the proxy".
      html = render_component(&ConnectionComponents.proxy_leg_badge/1, [])

      assert html =~ "plain"
      refute html =~ "mTLS"
    end
  end
end
