defmodule AlterneraProxyWeb.ObservatoryRunIdFilterTest do
  @moduledoc """
  The Observatory's "Run ID" filter — the other end of the load-test
  correlation headers. A request recorded during a load test carries
  `x-load-test-run-id`; pasting that value here finds the run that made it.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.TestRun

  @actor AlterneraProxy.SystemActor.new()

  setup %{conn: conn} do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    tenant = create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})

    admin =
      create_user(%{
        email: "obs_admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        is_super_admin: true
      })

    wanted = load_run("http", "small")
    other = load_run("https", "large")

    {:ok, conn: log_in_user(conn, admin), wanted: wanted, other: other}
  end

  defp load_run(protocol, payload) do
    run =
      TestRun.create!(
        %{
          type: :load,
          protocol: protocol,
          payload: payload,
          trigger: :manual,
          git_sha: "abc1234",
          git_branch: "main"
        },
        actor: @actor
      )

    TestRun.complete!(
      run.id,
      %{status: :passed, finished_at: DateTime.utc_now(), total_tests: 5, passed_count: 5},
      actor: @actor
    )

    run
  end

  test "the load tab renders the Run ID filter", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    assert has_element?(view, "input[name='filters[run_id]']")
  end

  test "a full run id narrows the list to that run", %{
    conn: conn,
    wanted: wanted,
    other: other
  } do
    {:ok, view, html} = live(conn, "/observatory?tab=load")

    assert html =~ wanted.id
    assert html =~ other.id

    filtered = render_change(view, "update_filters", %{"filters" => %{"run_id" => wanted.id}})

    assert filtered =~ wanted.id
    refute filtered =~ other.id
  end

  test "the id survives the round trip through the URL", %{conn: conn, wanted: wanted} do
    {:ok, view, _html} = live(conn, "/observatory?tab=load&filter_run_id=#{wanted.id}")

    assert has_element?(view, "input[name='filters[run_id]'][value='#{wanted.id}']")
    assert render(view) =~ wanted.id
  end

  test "surrounding whitespace is trimmed, as a pasted header value carries it", %{
    conn: conn,
    wanted: wanted,
    other: other
  } do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    filtered =
      render_change(view, "update_filters", %{"filters" => %{"run_id" => "  #{wanted.id}  "}})

    assert filtered =~ wanted.id
    refute filtered =~ other.id
  end

  test "the URL carries the trimmed id, not the raw one the field was given", %{
    conn: conn,
    wanted: wanted
  } do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    render_change(view, "update_filters", %{"filters" => %{"run_id" => "  #{wanted.id}  "}})

    # `build_url_params/2` has to own the key. When it does not, the raw
    # params value rides through on passthrough instead, so the URL keeps
    # the untrimmed string even though the query and the input use the
    # trimmed one — and every later patch re-sends it.
    assert run_id_param(assert_patch(view)) == wanted.id

    view |> element("#observatory-tabs button[phx-value-tab=system]") |> render_click()
    assert run_id_param(assert_patch(view)) == wanted.id
  end

  defp run_id_param(uri) do
    uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.get("filter_run_id")
  end

  test "a partial id matches as a prefix", %{conn: conn, wanted: wanted, other: other} do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    prefix = String.slice(wanted.id, 0, 8)
    filtered = render_change(view, "update_filters", %{"filters" => %{"run_id" => prefix}})

    assert filtered =~ wanted.id
    # UUIDv7 ids share a time prefix, so only assert the other run is gone
    # when the prefix actually distinguishes them.
    if not String.starts_with?(other.id, prefix), do: refute(filtered =~ other.id)
  end

  test "casing does not matter, for a full id or a prefix", %{
    conn: conn,
    wanted: wanted,
    other: other
  } do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    # A stored id is always lowercase, and `CAST(uuid AS TEXT)` yields
    # lowercase, so an uppercase needle only matches if both branches of the
    # filter are case-insensitive. The full-id branch gets that from
    # `Ecto.UUID.cast/1`; the prefix branch needs ILIKE.
    upper_full = String.upcase(wanted.id)

    assert render_change(view, "update_filters", %{"filters" => %{"run_id" => upper_full}}) =~
             wanted.id

    upper_prefix = wanted.id |> String.slice(0, 8) |> String.upcase()
    filtered = render_change(view, "update_filters", %{"filters" => %{"run_id" => upper_prefix}})

    assert filtered =~ wanted.id

    if not String.starts_with?(other.id, String.downcase(upper_prefix)),
      do: refute(filtered =~ other.id)
  end

  test "an id that matches nothing empties the list rather than erroring", %{
    conn: conn,
    wanted: wanted,
    other: other
  } do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    filtered =
      render_change(view, "update_filters", %{
        "filters" => %{"run_id" => "00000000-0000-0000-0000-000000000000"}
      })

    refute filtered =~ wanted.id
    refute filtered =~ other.id
    assert filtered =~ "Showing 0"
  end

  test "the run id stays out of the other pages' nav links", %{conn: conn, wanted: wanted} do
    {:ok, _view, html} = live(conn, "/observatory?tab=load&filter_run_id=#{wanted.id}")

    refute html =~ "/monitor?filter_run_id"
    refute html =~ "/search?filter_run_id"
  end

  test "a value that is not a uuid at all is matched, not crashed on", %{
    conn: conn,
    wanted: wanted
  } do
    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    filtered =
      render_change(view, "update_filters", %{"filters" => %{"run_id" => "not-a-uuid%_"}})

    refute filtered =~ wanted.id
  end

  test "clearing the filters drops the run id too", %{conn: conn, wanted: wanted, other: other} do
    {:ok, view, _html} = live(conn, "/observatory?tab=load&filter_run_id=#{wanted.id}")

    cleared = view |> element("button[phx-click=clear_filters]") |> render_click()

    assert cleared =~ wanted.id
    assert cleared =~ other.id
  end
end
