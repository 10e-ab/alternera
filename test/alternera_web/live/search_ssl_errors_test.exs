defmodule AlterneraWeb.SearchSslErrorsTest do
  @moduledoc """
  The SSL Errors type on the Search page, end to end: the simple filters,
  the error_id deep link, expanding a row without the monitor's remedies,
  sorting, the tree levels, the By Direction graph and advanced mode.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.ListFixtures
  alias Alternera.Search.QueryEncoder

  @type_path "/search?search_type=ssl_errors&time_range=60"
  # A page opened with no filter waits for Search; `run=true` runs it on
  # arrival, so a test that needs the unfiltered rows on screen gets them
  # at once instead of waiting `await/2` out.
  @run_path @type_path <> "&run=true"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-ssl-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    connection = ListFixtures.create_inbound_connection(tenant)

    expired =
      ListFixtures.create_certificate_error(tenant, %{
        host: "old-alpha.example.test",
        error_type: :expired,
        error_message: "alpha certificate has expired",
        server_certificate_pem:
          "-----BEGIN CERTIFICATE-----\nalpha-pem\n-----END CERTIFICATE-----"
      })

    ca =
      ListFixtures.create_certificate_error(tenant, %{
        host: "api-beta.example.test",
        port: 8443,
        error_type: :unknown_ca,
        error_message: "beta unable to get local issuer certificate"
      })

    client =
      ListFixtures.create_certificate_error(tenant, %{
        host: "phone-gamma.example.test",
        error_direction: :client_handshake,
        error_type: :alert_unknown_ca,
        error_message: "gamma client does not trust the proxy CA",
        inbound_connection_id: connection.id
      })

    {:ok,
     user: user, tenant: tenant, connection: connection, expired: expired, ca: ca, client: client}
  end

  test "a host filter with alternatives finds both", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&host=old-alpha|phone-gamma")

    await(view, &(&1 =~ "old-alpha.example.test" and &1 =~ "phone-gamma.example.test"))
    html = render(view)
    assert html =~ "old-alpha.example.test"
    assert html =~ "phone-gamma.example.test"
    refute html =~ "api-beta.example.test"
  end

  test "the Error Message filter matches text anywhere in the message", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&message=LOCAL%20ISSUER")

    await(view, &(&1 =~ "api-beta.example.test"))
    html = render(view)
    assert html =~ "api-beta.example.test"
    refute html =~ "old-alpha.example.test"
  end

  test "direction, error type and connection id filter", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&direction=client_handshake")

    await(view, &(&1 =~ "phone-gamma.example.test"))
    html = render(view)
    refute html =~ "old-alpha.example.test"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&error_type=unknown_ca")

    await(view, &(&1 =~ "api-beta.example.test"))
    html = render(view)
    refute html =~ "phone-gamma.example.test"
    refute html =~ "old-alpha.example.test"

    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @type_path <> "&inbound_connection_id=#{ctx.connection.id}"
      )

    await(view, &(&1 =~ "phone-gamma.example.test"))
    refute render(view) =~ "api-beta.example.test"
  end

  # A hex fragment of the row's own connection id, then two full ids joined
  # with `|`: the field takes one full uuid, so both show its error and the
  # search they run finds nothing — never the row the fragment is part of.
  test "a connection id that is not one full uuid is refused and matches nothing", ctx do
    fragment = String.slice(ctx.connection.id, 0, 8)
    other = Ecto.UUID.generate()

    for value <- [fragment, "#{ctx.connection.id}|#{other}"] do
      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.user),
          @type_path <> "&inbound_connection_id=#{URI.encode_www_form(value)}"
        )

      settled = wait_until(view, &(&1.scan_complete and not &1.search_loading))

      assert settled.filter_errors == %{inbound_connection_id: "Must be a valid UUID"}
      assert settled.displayed_count == 0
      refute render(view) =~ "phone-gamma.example.test"
    end
  end

  test "an error_id link fills the id and derives a range around the error", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        "/search?search_type=ssl_errors&error_id=#{ctx.ca.id}"
      )

    assert input_value(view, "filters[id]") == ctx.ca.id
    assert selected_time_range(view) == "custom"
    await(view, &(&1 =~ "api-beta.example.test"))
    refute render(view) =~ "old-alpha.example.test"
  end

  test "a row expands into the error details without the monitor's remedies", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&direction=upstream")

    await(view, &(&1 =~ "old-alpha.example.test"))

    render_click(view, "toggle_expand", %{"id" => ctx.expired.id})
    assert has_element?(view, "#cert-error-details-#{ctx.expired.id}")
    # The certificate is not in the row's select; expanding reads it.
    assert render(view) =~ "alpha-pem"
    # Skip / Import / Extract are the monitor tab's events.
    refute has_element?(view, "#actions-button-#{ctx.expired.id}")

    render_click(view, "toggle_expand", %{"id" => ctx.expired.id})
    refute has_element?(view, "#cert-error-details-#{ctx.expired.id}")
  end

  test "an expanded client row names its connection without the Show button", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&direction=client_handshake")

    await(view, &(&1 =~ "phone-gamma.example.test"))
    render_click(view, "toggle_expand", %{"id" => ctx.client.id})

    assert render(view) =~ ctx.connection.id

    refute has_element?(
             view,
             ~s|#cert-error-details-#{ctx.client.id} [phx-click="show_connection"]|
           )
  end

  test "the table sorts by port and the URL records it", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @run_path)

    await(view, &(&1 =~ "api-beta.example.test"))

    render_click(view, "sort", %{"field" => "port", "direction" => "desc"})
    path = assert_patch(view)
    assert path =~ "search_sort=port"
    assert path =~ "search_dir=desc"

    html = render(view)
    {beta_at, _} = :binary.match(html, "api-beta.example.test")
    {alpha_at, _} = :binary.match(html, "old-alpha.example.test")
    assert beta_at < alpha_at
  end

  test "the tree groups by host and error type", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @run_path <> "&search_view=tree&search_group_by=host,error_type"
      )

    await(view, &(&1 =~ "api-beta.example.test"))
    assert has_element?(view, "#search-remove-group-key-host")
    assert has_element?(view, "#search-remove-group-key-error_type")
    assert has_element?(view, "#search-tree-sort-form option[value=port]")
    html = render(view)
    assert html =~ "Unknown CA"
    assert html =~ "Client: Unknown CA"
  end

  test "the timeline switches to the By Direction graph and refuses HTTP's", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @run_path)

    await(view, &(&1 =~ "api-beta.example.test"))

    render_click(view, "switch_timeline_graph", %{"graph" => "error_directions"})
    path = assert_patch(view)
    assert path =~ "timeline_graph=error_directions"
    assert_push_event(view, "timeline:init", %{graph_type: "error_directions"})

    render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
    refute_patched(view)
  end

  describe "advanced mode" do
    test "an error type condition narrows the rows", ctx do
      query =
        tree([
          %{"field" => "error_type", "operator" => "in", "value" => ["expired", "unknown_ca"]}
        ])

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(query))

      await(view, &(&1 =~ "api-beta.example.test"))
      html = render(view)
      assert html =~ "old-alpha.example.test"
      refute html =~ "phone-gamma.example.test"
    end

    test "a host contains condition matches part of the host", ctx do
      query = tree([%{"field" => "host", "operator" => "contains", "value" => "phone-"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(query))

      await(view, &(&1 =~ "phone-gamma.example.test"))
      html = render(view)
      assert html =~ "phone-gamma.example.test"
      refute html =~ "api-beta.example.test"
    end

    test "the condition rows offer this type's fields and a new one starts on host", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.user), advanced_path(tree([])))

      view |> element("button", "+ Add Condition") |> render_click()
      path = assert_patch(view)

      %{"advanced_query" => encoded} =
        path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      {:ok, decoded} = QueryEncoder.decode(encoded)
      assert [%{"field" => "host", "operator" => "contains"}] = decoded["conditions"]

      assert has_element?(view, "#advanced-search-tab select option[value=error_type]")
      assert has_element?(view, "#advanced-search-tab select option[value=port]")
      refute has_element?(view, "#advanced-search-tab select option[value=url]")
      refute has_element?(view, "#advanced-search-tab select option[value=status_code]")
    end
  end

  defp tree(conditions) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => Enum.map(conditions, &Map.put(&1, "enabled", true)),
      "groups" => []
    }
  end

  defp advanced_path(query) do
    "/search?search_type=ssl_errors&search_tab=advanced&time_range=60&advanced_query=" <>
      URI.encode_www_form(QueryEncoder.encode(query))
  end

  # Results and the scan status land asynchronously. Up to 5 s, then it
  # fails: a wait that runs out silently hid a search that never ran.
  defp await(view, pred, tries \\ 250) do
    cond do
      pred.(render(view)) ->
        :ok

      tries == 0 ->
        flunk("the page never rendered what the test waits for")

      true ->
        Process.sleep(20)
        await(view, pred, tries - 1)
    end
  end

  defp wait_until(view, pred, tries \\ 150) do
    assigns = :sys.get_state(view.pid).socket.assigns

    cond do
      pred.(assigns) ->
        assigns

      tries == 0 ->
        flunk("condition never held; search_loading=#{assigns.search_loading}")

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end

  defp selected_time_range(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|select[name="filters[time_range]"] option[selected]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp input_value(view, name) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="#{name}"]|)
    |> Floki.attribute("value")
    |> List.first()
  end
end
