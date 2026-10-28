defmodule AlterneraProxyWeb.Components.BlockedAddressNoteTest do
  @moduledoc """
  The fix-it note under an exchange or an inbound connection the SSRF guard
  refused: shown for `:refused_address` and `"ssrf_blocked"` only, naming
  the host to allow, with the allowlist and the `SSRF_CONNECT_ALLOWLIST`
  line for the operator and neither for anyone else. With the `:multi_user`
  gate on, the operator's first fix is the Admin → System card and the line
  (built from the configured list alone) is the alternative.

  `async: false`: the tests set the `:ssrf_connect_allowlist` app env and
  the VM-global saved-allowlist snapshot. The gate is off unless a test
  turns it on (`put_test_override/2`, scoped to the test process).
  """
  use AlterneraProxy.DataCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.InboundConnection
  alias AlterneraProxy.Proxy.SsrfAllowlist
  alias AlterneraProxyWeb.Components.BlockedAddressNote
  alias AlterneraProxyWeb.Components.ConnectionComponents
  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  setup do
    previous = Application.fetch_env(:alternera_proxy, :ssrf_connect_allowlist)
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["localhost", "127.0.0.1"])
    Licensing.put_test_override(:features, %{multi_user: false})

    on_exit(fn ->
      SsrfAllowlist.clear_saved()

      case previous do
        {:ok, value} -> Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, value)
        :error -> Application.delete_env(:alternera_proxy, :ssrf_connect_allowlist)
      end
    end)

    :ok
  end

  defp refused(extra \\ %{}) do
    Map.merge(
      %{
        id: "ex1",
        url: "http://internal.example:8080/admin",
        termination: :proxy_refused,
        termination_reason: :refused_address
      },
      extra
    )
  end

  defp note(exchange, operator) do
    render_component(&BlockedAddressNote.exchange_note/1,
      exchange: exchange,
      operator: operator,
      id: "note"
    )
    |> LazyHTML.from_fragment()
  end

  defp conn_note(conn, operator) do
    render_component(&BlockedAddressNote.connection_note/1,
      conn: conn,
      operator: operator,
      id: "note"
    )
    |> LazyHTML.from_fragment()
  end

  defp has?(doc, selector), do: LazyHTML.query(doc, selector) |> Enum.count() > 0
  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  describe "when it shows" do
    test "a refused address shows it, as an atom or as a string" do
      assert has?(note(refused(), false), "#note")
      assert has?(note(refused(%{termination_reason: "refused_address"}), false), "#note")
    end

    test "a policy refusal, another reason or none does not" do
      refute has?(note(refused(%{termination_reason: :refused_policy}), true), "#note")
      refute has?(note(refused(%{termination_reason: :refused_capacity}), true), "#note")
      refute has?(note(refused(%{termination: nil, termination_reason: nil}), true), "#note")
      refute has?(note(%{id: "x", url: "http://a.example/"}, true), "#note")
    end

    test "every reader gets the link to why the proxy refuses these addresses" do
      for operator <- [true, false] do
        doc = note(refused(), operator)

        assert doc |> LazyHTML.query("#note-docs") |> LazyHTML.attribute("href") ==
                 ["/docs/blocked-upstream-addresses#why-the-proxy-refuses-these-addresses"]
      end
    end
  end

  describe "the operator" do
    test "sees the current allowlist and the line that adds the host" do
      doc = note(refused(), true)

      assert text(doc, "#note-allowlist") =~ "localhost,127.0.0.1"

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,internal.example"

      assert text(doc, "#note") =~ "restart"
      refute has?(doc, "#note-ask")
    end

    test "an empty allowlist gives a line with the host alone" do
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])
      doc = note(refused(), true)

      assert String.trim(text(doc, "#note-env")) == "SSRF_CONNECT_ALLOWLIST=internal.example"
      assert text(doc, "#note-allowlist") =~ "empty"
    end

    test "a reverse-site host already allowed gets the link-local explanation, not the line" do
      doc =
        note(
          refused(%{
            reverse_site_id: Ash.UUID.generate(),
            reverse_site_upstream_host: "localhost"
          }),
          true
        )

      assert text(doc, "#note-allowed") =~ "link-local"
      refute has?(doc, "#note-env")
    end

    test "a forward host already allowed is said to have been allowed since" do
      doc = note(refused(%{url: "http://localhost:4000/"}), true)

      assert text(doc, "#note-allowed") =~ "before it was added"
      refute has?(doc, "#note-env")
    end
  end

  describe "the operator, without the multi_user gate" do
    test "gets no card link, and a saved list neither counts nor reaches the line" do
      SsrfAllowlist.put_saved(["saved.lan"])
      doc = note(refused(), true)

      refute has?(doc, "#note-card")
      refute text(doc, "#note-allowlist") =~ "saved.lan"

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,internal.example"
    end
  end

  describe "the operator, with the multi_user gate" do
    setup do
      Licensing.put_test_override(:features, %{multi_user: true})
      SsrfAllowlist.put_saved(["saved.lan"])
      :ok
    end

    test "is pointed at the System card first, with the line as the alternative" do
      doc = note(refused(), true)

      assert text(doc, "#note-card") =~ "internal.example"
      assert text(doc, "#note-card") =~ "applies at once"

      assert doc |> LazyHTML.query("#note-card-link") |> LazyHTML.attribute("href") ==
               ["/admin?admin_tab=system#system-ssrf-allowlist-card"]

      assert text(doc, "#note") =~ "restart"
      assert has?(doc, "#note-env")
    end

    test "the allowlist shown is the effective one, the line the configured one" do
      doc = note(refused(), true)

      assert text(doc, "#note-allowlist") =~ "localhost,127.0.0.1,saved.lan"

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,internal.example"
    end

    test "a host on the saved list counts as already allowed" do
      doc = note(refused(%{url: "http://saved.lan/x"}), true)

      assert text(doc, "#note-allowed") =~ "before it was added"
      refute has?(doc, "#note-card")
      refute has?(doc, "#note-env")
    end

    test "everyone else still gets neither the card nor the line" do
      doc = note(refused(), false)

      assert has?(doc, "#note-ask")
      refute has?(doc, "#note-card")
      refute has?(doc, "#note-env")
    end
  end

  describe "everyone else" do
    test "is told to ask whoever runs the installation, without the allowlist or the line" do
      doc = note(refused(), false)

      assert text(doc, "#note-ask") =~ "Whoever runs this installation"
      assert text(doc, "#note-ask") =~ "internal.example"
      refute has?(doc, "#note-env")
      refute has?(doc, "#note-allowlist")
      refute text(doc, "#note") =~ "SSRF_CONNECT_ALLOWLIST"
      refute text(doc, "#note") =~ "127.0.0.1"
    end
  end

  describe "a link-local or metadata address" do
    test "the operator is told it is never allowed, without the allowlist or the line" do
      doc = note(refused(%{url: "http://169.254.169.254/latest"}), true)

      assert text(doc, "#note-never") =~ "never"
      assert text(doc, "#note-never") =~ "169.254.169.254"
      refute has?(doc, "#note-env")
      refute has?(doc, "#note-allowlist")
      refute has?(doc, "#note-card")
      refute text(doc, "#note") =~ "SSRF_CONNECT_ALLOWLIST"
      assert has?(doc, "#note-docs")
    end

    test "the operator gets no card with the multi_user gate on either" do
      Licensing.put_test_override(:features, %{multi_user: true})
      doc = note(refused(%{url: "http://169.254.169.254/latest"}), true)

      assert has?(doc, "#note-never")
      refute has?(doc, "#note-card")
      refute has?(doc, "#note-env")
    end

    test "everyone else gets the same note, not told to ask" do
      doc = note(refused(%{url: "http://169.254.169.254/latest"}), false)

      assert text(doc, "#note-never") =~ "never"
      refute has?(doc, "#note-ask")
    end

    test "an IPv6 metadata literal in a URL counts too" do
      exchange = refused(%{url: "http://[fd00:ec2::254]/"})

      assert BlockedAddressNote.exchange_host(exchange) == "fd00:ec2::254"
      assert has?(note(exchange, true), "#note-never")
    end

    test "a private address still gets the operator's note" do
      doc = note(refused(%{url: "http://10.0.0.4/"}), true)

      assert has?(doc, "#note-env")
      refute has?(doc, "#note-never")
    end

    test "an inbound connection to one gets it as well" do
      doc = conn_note(%{close_reason: "ssrf_blocked", target_host: "169.254.169.254"}, true)

      assert has?(doc, "#note-never")
      refute has?(doc, "#note-env")
    end
  end

  describe "the allowlist shown" do
    test "names a host on both the configured and the saved list once" do
      Licensing.put_test_override(:features, %{multi_user: true})
      SsrfAllowlist.put_saved(["localhost", "10.9.9.9"])

      allowlist = text(note(refused(), true), "#note-allowlist")

      assert length(String.split(allowlist, "localhost")) == 2
      assert allowlist =~ "10.9.9.9"
    end
  end

  describe "the host" do
    test "a pipeline's forwarded URL wins: it is the target that was dialed" do
      assert BlockedAddressNote.exchange_host(
               refused(%{forwarded_url: "http://db.internal:5432/x"})
             ) == "db.internal"

      assert BlockedAddressNote.exchange_host(refused(%{forwarded_url: "http://[fd00::1]:80/"})) ==
               "fd00::1"
    end

    test "a rewritten Host header alone does not move the host" do
      assert BlockedAddressNote.exchange_host(refused(%{forwarded_host: "elsewhere.lan"})) ==
               "internal.example"
    end

    test "otherwise the URL's host, a CONNECT row's included" do
      assert BlockedAddressNote.exchange_host(refused()) == "internal.example"

      assert BlockedAddressNote.exchange_host(refused(%{url: "https://10.0.0.7:443"})) ==
               "10.0.0.7"
    end

    test "a reverse-site row takes the site's upstream, never the client's hostname" do
      site_row = refused(%{reverse_site_id: Ash.UUID.generate(), url: "https://shop.example/"})

      assert BlockedAddressNote.exchange_host(site_row) == nil

      assert BlockedAddressNote.exchange_host(
               Map.put(site_row, :reverse_site_upstream_host, "backend.lan")
             ) == "backend.lan"

      # Without the upstream the note still shows, without a host or a line.
      doc = note(site_row, true)
      assert has?(doc, "#note")
      refute has?(doc, "#note-env")
      refute text(doc, "#note") =~ "shop.example"
    end

    test "put_reverse_site_upstream/3 reads the site as the viewer, under the tenant" do
      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})

      site =
        create_reverse_site!(tenant,
          hostname: "shop-#{System.unique_integer([:positive])}.example",
          upstream_host: "localhost",
          upstream_port: 8081
        )

      row = refused(%{reverse_site_id: site.id})

      assert BlockedAddressNote.put_reverse_site_upstream(row, user, tenant.id)
             |> BlockedAddressNote.exchange_host() == "localhost"

      # Nothing is read for another reason or a retargeted request.
      policy = %{row | termination_reason: :refused_policy}
      assert BlockedAddressNote.put_reverse_site_upstream(policy, user, tenant.id) == policy

      moved = Map.put(row, :forwarded_url, "http://elsewhere.lan/")
      assert BlockedAddressNote.put_reverse_site_upstream(moved, user, tenant.id) == moved
    end
  end

  describe "an inbound connection" do
    test "closed as ssrf_blocked names its target host" do
      doc = conn_note(%{close_reason: "ssrf_blocked", target_host: "10.1.2.3"}, true)

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,10.1.2.3"
    end

    test "without a target host gets the note without a host or a line" do
      doc = conn_note(%{close_reason: "ssrf_blocked", target_host: nil}, true)

      assert text(doc, "#note") =~ "this connection was going to"
      assert has?(doc, "#note-allowlist")
      refute has?(doc, "#note-env")
    end

    test "closed for another reason gets none" do
      refute has?(
               conn_note(%{close_reason: "client_closed", target_host: "a.lan"}, true),
               "#note"
             )
    end
  end

  describe "in the details panels" do
    test "the exchange details carry the note after the termination" do
      tenant = create_tenant()

      exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "http://internal.example/admin",
          status_code: 502,
          request_headers: %{"host" => "internal.example"},
          request_text_body: "",
          requested_at: DateTime.utc_now(),
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          termination: :proxy_refused,
          termination_reason: :refused_address
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      doc =
        render_component(&HttpExchangeComponents.http_exchange_details/1,
          exchange: exchange,
          tenant_id: tenant.id,
          operator: true
        )
        |> LazyHTML.from_fragment()

      assert has?(doc, "#blocked-address-note-#{exchange.id}")
      assert has?(doc, "#blocked-address-note-#{exchange.id}-env")
    end

    test "the inbound connection details carry the note after the close reason" do
      conn = %InboundConnection{
        id: Ash.UUID.generate(),
        connection_id: "c1",
        connected_at: DateTime.utc_now(),
        disconnected_at: DateTime.utc_now(),
        client_ip: "127.0.0.1",
        client_port: 50_000,
        target_host: "10.1.2.3",
        target_port: 443,
        connection_type: :https,
        close_reason: "ssrf_blocked"
      }

      doc =
        render_component(&ConnectionComponents.inbound_connection_details/1,
          # The tables hand the details plain maps (`@conn[:field]` reads).
          conn: Map.from_struct(conn),
          actions: false
        )
        |> LazyHTML.from_fragment()

      assert has?(doc, "#conn-blocked-address-note-#{conn.id}")
      assert text(doc, "#conn-blocked-address-note-#{conn.id}-ask") =~ "10.1.2.3"
    end
  end
end
