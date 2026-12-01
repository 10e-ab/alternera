defmodule AlterneraProxyWeb.Components.BlockedAddressNoteTest do
  @moduledoc """
  The fix-it note under an exchange or an inbound connection the SSRF guard
  refused: shown for `:refused_address` and `"ssrf_blocked"` only, naming
  the host to allow, with the allowlist and the `SSRF_CONNECT_ALLOWLIST`
  line for the operator and neither for anyone else. With the `:multi_user`
  gate on, the operator's first fix is the Admin → System card and the line
  (built from the configured list alone) is the alternative. An entry
  answers for one door, so "already allowed" is asked for the door of the
  refusal, and the entry to add is `host@forward` for a forward target and
  the bare host for a reverse site's upstream.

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
  alias AlterneraProxy.SsrfAllowlist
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
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,internal.example@forward"

      assert text(doc, "#note") =~ "restart"
      refute has?(doc, "#note-ask")
    end

    test "an empty allowlist gives a line with the host alone" do
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])
      doc = note(refused(), true)

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=internal.example@forward"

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
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["localhost@both"])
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
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,internal.example@forward"
    end
  end

  describe "the operator, with the multi_user gate" do
    setup do
      Licensing.put_test_override(:features, %{multi_user: true})
      SsrfAllowlist.put_saved(["saved.lan@forward"])
      :ok
    end

    test "is pointed at the Allowed addresses page first, with the line as the alternative" do
      doc = note(refused(), true)

      assert text(doc, "#note-card") =~ "internal.example@forward"
      assert text(doc, "#note-card") =~ "applies at once"

      assert doc |> LazyHTML.query("#note-card-link") |> LazyHTML.attribute("href") ==
               ["/admin?admin_tab=allowed_addresses"]

      assert text(doc, "#note") =~ "restart"
      assert has?(doc, "#note-env")
    end

    test "the allowlist shown is the effective one, the line the configured one" do
      doc = note(refused(), true)

      assert text(doc, "#note-allowlist") =~ "localhost,127.0.0.1,saved.lan@forward"

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,internal.example@forward"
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

  describe "the door of the refusal" do
    @host "internal.example"

    defp allow(entries),
      do: Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, entries)

    defp site_row(extra \\ %{}) do
      refused(
        Map.merge(
          %{
            reverse_site_id: Ash.UUID.generate(),
            url: "https://shop.example/",
            reverse_site_upstream_host: @host,
            reverse_site_upstream_port: 8081
          },
          extra
        )
      )
    end

    test "a forward refusal is not allowed by a bare host, and the line adds host@forward" do
      allow([@host])
      doc = note(refused(), true)

      refute has?(doc, "#note-allowed")
      assert text(doc, "#note-allowlist") =~ "@forward"

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=#{@host},#{@host}@forward"
    end

    test "a forward refusal is allowed by host@forward and by host@both" do
      for entry <- ["#{@host}@forward", "#{@host}@both"] do
        allow([entry])
        doc = note(refused(), true)

        assert has?(doc, "#note-allowed"), entry
        refute has?(doc, "#note-env"), entry
      end
    end

    test "a forward refusal on another port than the entry's is not allowed" do
      allow(["#{@host}:9000@forward"])
      refute has?(note(refused(), true), "#note-allowed")

      allow(["#{@host}:8080@forward"])
      assert has?(note(refused(), true), "#note-allowed")
    end

    test "a forward note names the entry for the port alone, an IPv6 one bracketed" do
      assert text(note(refused(), true), "#note-port") =~ "#{@host}:8080@forward"

      doc = note(refused(%{url: "http://[fd00::7]:8443/"}), true)
      assert text(doc, "#note-port") =~ "[fd00::7]:8443@forward"
      assert String.trim(text(doc, "#note-env")) =~ ~r/,fd00::7@forward$/
    end

    test "a reverse site's upstream is allowed by the bare host" do
      allow([@host])
      doc = note(site_row(), true)

      assert text(doc, "#note-allowed") =~ "link-local"
      refute has?(doc, "#note-env")
    end

    test "a reverse site's upstream is not allowed by host@forward, and the line adds the bare host" do
      allow(["#{@host}@forward"])
      doc = note(site_row(), true)

      refute has?(doc, "#note-allowed")
      refute has?(doc, "#note-port")

      assert String.trim(text(doc, "#note-env")) ==
               "SSRF_CONNECT_ALLOWLIST=#{@host}@forward,#{@host}"
    end

    test "a reverse site's upstream on another port than the entry's is not allowed" do
      allow(["#{@host}:9000"])
      refute has?(note(site_row(), true), "#note-allowed")

      allow(["#{@host}:8081"])
      assert has?(note(site_row(), true), "#note-allowed")
    end

    test "a request a pipeline sent elsewhere from a reverse site is a forward dial" do
      allow(["db.internal"])
      row = site_row(%{forwarded_url: "http://db.internal:5432/x"})

      assert BlockedAddressNote.exchange_door(row) == :forward
      assert BlockedAddressNote.exchange_port(row) == 5432

      doc = note(row, true)
      refute has?(doc, "#note-allowed")
      assert String.trim(text(doc, "#note-env")) =~ ~r/,db\.internal@forward$/
    end

    test "an inbound connection is a forward dial on its target port" do
      conn = %{close_reason: "ssrf_blocked", target_host: "10.1.2.3", target_port: 443}

      allow(["10.1.2.3"])
      refute has?(conn_note(conn, true), "#note-allowed")

      allow(["10.1.2.3:443@forward"])
      assert has?(conn_note(conn, true), "#note-allowed")
    end

    test "with its port unknown, only an entry for every port says it is allowed" do
      conn = %{close_reason: "ssrf_blocked", target_host: "10.1.2.3"}

      allow(["10.1.2.3:5432@forward"])
      refute has?(conn_note(conn, true), "#note-allowed")

      allow(["10.1.2.3@forward"])
      assert has?(conn_note(conn, true), "#note-allowed")
    end

    test "env_line/3 and allow_entry/2,3 name the entry for the door" do
      assert BlockedAddressNote.env_line(["a:1@both"], "h.lan", :forward) ==
               "SSRF_CONNECT_ALLOWLIST=a:1@both,h.lan@forward"

      assert BlockedAddressNote.env_line(["a:1@both"], "h.lan", :reverse) ==
               "SSRF_CONNECT_ALLOWLIST=a:1@both,h.lan"

      assert BlockedAddressNote.env_line(["a"], nil, :forward) == nil
      assert BlockedAddressNote.allow_entry("h.lan", 8081, :reverse) == "h.lan:8081"
      assert BlockedAddressNote.allow_entry("fd00::7", 443, :forward) == "[fd00::7]:443@forward"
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

      read = BlockedAddressNote.put_reverse_site_upstream(row, user, tenant.id)
      assert BlockedAddressNote.exchange_host(read) == "localhost"
      assert BlockedAddressNote.exchange_port(read) == 8081
      assert BlockedAddressNote.exchange_door(read) == :reverse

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
               "SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,10.1.2.3@forward"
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
