defmodule ReactiveProxyWeb.Security.CspHeadersTest do
  use ReactiveProxyWeb.ConnCase, async: true

  describe "Content-Security-Policy headers" do
    test "CSP header is present on browser routes", %{conn: conn} do
      # Test a simple browser route (uses :browser pipeline)
      conn = get(conn, ~p"/download-certificate")

      # Get the CSP header
      csp_header = get_resp_header(conn, "content-security-policy")

      # Verify CSP header is present
      assert length(csp_header) > 0, "CSP header should be present"

      csp_value = List.first(csp_header)

      # Verify key CSP directives are present
      assert csp_value =~ "default-src 'self'",
             "CSP should restrict default sources to self"

      assert csp_value =~ "connect-src 'self' ws: wss:",
             "CSP should allow websockets for LiveView"

      assert csp_value =~ "script-src 'self'",
             "CSP should include script-src directive"

      assert csp_value =~ "frame-ancestors 'none'",
             "CSP should prevent clickjacking with frame-ancestors"
    end

    test "CSP header contains required LiveView directives", %{conn: conn} do
      conn = get(conn, ~p"/download-certificate")
      csp_header = get_resp_header(conn, "content-security-policy") |> List.first()

      # LiveView requirements
      assert csp_header =~ "connect-src 'self' ws: wss:",
             "CSP must allow websockets for LiveView"

      assert csp_header =~ "unsafe-inline", "CSP must allow inline scripts for LiveView"
      assert csp_header =~ "unsafe-eval", "CSP must allow eval for LiveView"
    end

    test "CSP header includes security best practices", %{conn: conn} do
      conn = get(conn, ~p"/download-certificate")
      csp_header = get_resp_header(conn, "content-security-policy") |> List.first()

      # Security best practices
      assert csp_header =~ "base-uri 'self'", "CSP should restrict base URI"
      assert csp_header =~ "form-action 'self'", "CSP should restrict form actions"

      assert csp_header =~ "frame-ancestors 'none'",
             "CSP should prevent embedding in frames"
    end
  end
end
