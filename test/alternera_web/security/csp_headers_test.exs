defmodule AlterneraWeb.Security.CspHeadersTest do
  use AlterneraWeb.ConnCase, async: true

  describe "Content-Security-Policy headers" do
    test "CSP header is present on browser routes", %{conn: conn} do
      # Test a simple browser route (uses :browser pipeline)
      conn = get(conn, ~p"/sign-in")

      # Get the CSP header
      csp_header = get_resp_header(conn, "content-security-policy")

      # Verify CSP header is present
      assert csp_header != [], "CSP header should be present"

      csp_value = List.first(csp_header)

      # Verify key CSP directives are present
      assert csp_value =~ "default-src 'self'",
             "CSP should restrict default sources to self"

      assert csp_value =~ "connect-src 'self';",
             "CSP should allow only the page's own origin, which covers LiveView's socket"

      assert csp_value =~ "script-src 'self'",
             "CSP should include script-src directive"

      assert csp_value =~ "frame-ancestors 'none'",
             "CSP should prevent clickjacking with frame-ancestors"
    end

    # A picture in a text somebody else wrote would tell its host who read it.
    test "a page loads no picture from another host", %{conn: conn} do
      assert conn |> get(~p"/sign-in") |> directive("img-src") =~ ~r/\bdata: blob:\z/
    end

    # Inline scripts run only with the request's nonce: an injected <script>
    # or on* attribute does not. Alpine runs on its CSP build, so nothing
    # needs eval either.
    test "script-src takes a per-request nonce and allows neither inline nor eval",
         %{conn: conn} do
      first = get(conn, ~p"/sign-in")
      script_src = directive(first, "script-src")

      refute script_src =~ "unsafe-inline"
      refute script_src =~ "unsafe-eval"
      assert [_, nonce] = Regex.run(~r/'nonce-([A-Za-z0-9+\/=_-]+)'/, script_src)

      second = get(build_conn(), ~p"/sign-in")
      refute directive(second, "script-src") =~ nonce

      # Every inline script on the page carries it.
      inline =
        first
        |> html_response(200)
        |> LazyHTML.from_document()
        |> LazyHTML.query("script:not([src])")
        |> Enum.map(&LazyHTML.attribute(&1, "nonce"))

      assert inline != []
      assert Enum.all?(inline, &(&1 == [nonce]))
    end

    # LiveDashboard renders inline scripts of its own; without the nonce they
    # would no longer run. (The Oban dashboard takes the same option, but
    # Oban does not run under test.)
    test "LiveDashboard puts the nonce on its inline scripts", %{conn: conn} do
      operator = Alternera.TestHelpers.create_user(%{is_super_admin: true})
      conn = Alternera.TestHelpers.log_in_user(conn, operator)

      for path <- ["/dev/dashboard/home"] do
        resp = get(conn, path)
        [_, nonce] = Regex.run(~r/'nonce-([^']+)'/, directive(resp, "script-src"))

        inline =
          resp
          |> html_response(200)
          |> LazyHTML.from_document()
          |> LazyHTML.query("script:not([src])")
          |> Enum.map(&LazyHTML.attribute(&1, "nonce"))

        assert inline != [], "#{path} has no inline script to check"
        assert Enum.all?(inline, &(&1 == [nonce])), "#{path}: #{inspect(inline)}"
      end
    end

    test "the page carries no inline event handler", %{conn: conn} do
      html = conn |> get(~p"/sign-in") |> html_response(200)
      refute html =~ ~r/\son[a-z]+=/i
    end

    # The CSP refuses inline handlers, so one in a template or in markup the
    # bundle builds would silently do nothing. Use a JS command, a hook or a
    # listener.
    test "no template or script source writes an inline event handler" do
      handler =
        ~r/<[^>]*\son(click|change|submit|input|load|error|key\w+|mouse\w+|focus|blur)\s*=/i

      offenders =
        (Path.wildcard("lib/**/*.{ex,heex}") ++ Path.wildcard("assets/js/**/*.js"))
        |> Enum.reject(&String.starts_with?(&1, "assets/js/vendor/"))
        |> Enum.filter(&(&1 |> File.read!() |> String.match?(handler)))

      assert offenders == []
    end

    # Alpine's CSP build evaluates a dotted path and nothing else; an operator,
    # a call or an object literal logs a warning and the directive does
    # nothing. Anything more belongs in the component (assets/js/hooks).
    test "every Alpine expression in a template is a dotted path" do
      directive =
        ~r/\s(x-(?:data|init|show|text|html|model|if|effect|bind:[\w.-]+|on:[\w.:-]+)|:[a-z][\w-]*|@[a-z][\w.:-]*)="([^"]*)"/

      path = ~r/^[A-Za-z_$][\w$]*(\.[A-Za-z_$][\w$]*)*$/

      offenders =
        for file <- Path.wildcard("lib/alternera_web/**/*.{ex,heex}"),
            [_, name, expr] <- Regex.scan(directive, File.read!(file)),
            not String.match?(expr, path) or name == "x-model",
            do: {file, name, expr}

      # x-model is refused whatever it binds: its setter is evaluated as
      # `<path> = __placeholder`, which the CSP build cannot run. Bind the
      # value and handle the input event instead.
      assert offenders == []
    end

    test "CSP header includes security best practices", %{conn: conn} do
      conn = get(conn, ~p"/sign-in")
      csp_header = get_resp_header(conn, "content-security-policy") |> List.first()

      # Security best practices
      assert csp_header =~ "base-uri 'self'", "CSP should restrict base URI"
      assert csp_header =~ "form-action 'self'", "CSP should restrict form actions"

      assert csp_header =~ "frame-ancestors 'none'",
             "CSP should prevent embedding in frames"
    end
  end

  defp directive(conn, name) do
    conn
    |> get_resp_header("content-security-policy")
    |> List.first()
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&String.starts_with?(&1, name <> " "))
  end
end
