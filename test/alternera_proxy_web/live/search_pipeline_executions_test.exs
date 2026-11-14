defmodule AlterneraProxyWeb.SearchPipelineExecutionsTest do
  @moduledoc """
  The Pipeline Executions type on the Search page, end to end: the simple
  filters (pipeline name, outcome, host, processing time), the execution_id
  deep link, expanding a row into the Executions tab's details, sorting,
  the tree, the three graphs, advanced mode, and the exchange's caller and
  usage plan copied onto each row.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1, insert_pipeline_execution: 1]

  alias AlterneraProxy.Search.QueryEncoder

  @type_path "/search?search_type=pipeline_executions&time_range=60"
  # A bare type URL waits for Search; any filter makes it a deep link that
  # runs on arrival.
  @all_path @type_path <> "&pipeline=checkout|auth"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-pex-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    checkout = insert_pipeline(%{tenant_id: tenant.id, name: "Checkout guard"})
    auth = insert_pipeline(%{tenant_id: tenant.id, name: "Auth header"})

    gold =
      AlterneraProxy.Accounts.UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Gold partners", rate_requests: 10, rate_per_seconds: 1},
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false)

    fast =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: checkout.id,
        pipeline_revision: 3,
        original_url: "http://shop-alpha.example.test/cart",
        step_time_us: 400,
        response_time_us: 12_000,
        status_code: 200,
        caller_key: "user:0192f3a0-0000-7000-8000-000000000001",
        caller_name: "Partner A",
        usage_plan_id: gold.id
      })

    slow =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: checkout.id,
        pipeline_revision: 4,
        original_url: "http://shop-alpha.example.test/pay",
        step_time_us: 9_000,
        response_time_us: 80_000,
        status_code: 502,
        success: false,
        error_message: "upstream refused the connection",
        caller_key: "subject:0192f3a0-0000-7000-8000-0000000000aa:svc-reports",
        caller_name: "svc-reports"
      })

    other =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: auth.id,
        pipeline_revision: 1,
        method: "POST",
        original_url: "http://login-beta.example.test/token",
        step_time_us: 50,
        response_time_us: 3_000,
        status_code: 201
      })

    {:ok,
     user: user,
     tenant: tenant,
     checkout: checkout,
     auth: auth,
     fast: fast,
     slow: slow,
     other: other}
  end

  test "the type is in the strip and lists every execution with its pipeline", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @all_path)

    assert has_element?(view, "#search-type-tabs [data-tab-item]", "Pipeline Executions")
    await(view, &(&1 =~ "login-beta.example.test"))
    html = render(view)
    assert html =~ "Checkout guard"
    assert html =~ "Auth header"
    assert html =~ "rev 4"
  end

  test "a link with no filter that asks to run lands on results", ctx do
    # The pipeline executions' Open in Search (`run=true`).
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&run=true")
    await(view, &(&1 =~ "login-beta.example.test"))
  end

  test "the Pipeline filter matches names, with alternatives", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&pipeline=AUTH")

    await(view, &(&1 =~ "login-beta.example.test"))
    html = render(view)
    refute html =~ "shop-alpha.example.test"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&pipeline=checkout|auth")

    await(view, &(&1 =~ "login-beta.example.test" and &1 =~ "shop-alpha.example.test"))
  end

  test "outcome, host, status and processing time filter", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&outcome=failed")

    await(view, &(&1 =~ "shop-alpha.example.test/pay"))
    html = render(view)
    refute html =~ "shop-alpha.example.test/cart"
    refute html =~ "login-beta.example.test"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&host=login-beta")

    await(view, &(&1 =~ "login-beta.example.test"))
    refute render(view) =~ "shop-alpha.example.test"

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&status=5xx")
    await(view, &(&1 =~ "shop-alpha.example.test/pay"))
    refute render(view) =~ "shop-alpha.example.test/cart"

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&min_time=1")
    await(view, &(&1 =~ "shop-alpha.example.test/pay"))
    html = render(view)
    refute html =~ "shop-alpha.example.test/cart"
    refute html =~ "login-beta.example.test"
  end

  test "a processing time that is not a number is refused", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&min_time=fast")

    settled = wait_until(view, &(&1.scan_complete and not &1.search_loading))
    assert %{min_time: _} = settled.filter_errors
  end

  test "an execution_id link fills the id and derives a range around it", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        "/search?search_type=pipeline_executions&execution_id=#{ctx.other.id}"
      )

    assert input_value(view, "filters[id]") == ctx.other.id
    await(view, &(&1 =~ "login-beta.example.test"))
    refute render(view) =~ "shop-alpha.example.test"
  end

  test "the exchange filter keeps this type", ctx do
    exchange_id = Ecto.UUID.generate()

    insert_pipeline_execution(%{
      tenant_id: ctx.tenant.id,
      pipeline_id: ctx.auth.id,
      exchange_id: exchange_id,
      original_url: "http://gamma-only.example.test/x"
    })

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&exchange=#{exchange_id}")

    await(view, &(&1 =~ "gamma-only.example.test"))
    html = render(view)
    refute html =~ "login-beta.example.test"
    assert has_element?(view, "#search-type-tabs .alternera-tab-active", "Pipeline Executions")
  end

  test "a row expands into the execution's details", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&outcome=failed")

    await(view, &(&1 =~ "shop-alpha.example.test/pay"))
    render_click(view, "toggle_expand", %{"id" => ctx.slow.id})
    assert has_element?(view, "#pipeline-execution-row-#{ctx.slow.id}")
    assert render(view) =~ "upstream refused the connection"
  end

  test "the table sorts by processing time and the URL records it", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @all_path)

    await(view, &(&1 =~ "login-beta.example.test"))
    render_click(view, "sort", %{"field" => "step_time_us", "direction" => "desc"})
    path = assert_patch(view)
    assert path =~ "search_sort=step_time_us"

    html = render(view)
    {slow_at, _} = :binary.match(html, "shop-alpha.example.test/pay")
    {other_at, _} = :binary.match(html, "login-beta.example.test")
    assert slow_at < other_at
  end

  test "the table sorts by method", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @all_path)

    await(view, &(&1 =~ "login-beta.example.test"))
    render_click(view, "sort", %{"field" => "method", "direction" => "desc"})
    assert assert_patch(view) =~ "search_sort=method"

    html = render(view)
    {post_at, _} = :binary.match(html, "login-beta.example.test")
    {get_at, _} = :binary.match(html, "shop-alpha.example.test")
    assert post_at < get_at
  end

  test "the tree groups by pipeline and revision", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @all_path <> "&search_view=tree&search_group_by=pipeline,revision"
      )

    await(view, &(&1 =~ "Checkout guard"))
    assert has_element?(view, "#search-remove-group-key-pipeline")
    assert has_element?(view, "#search-remove-group-key-revision")
    # The revision level sits under the collapsed pipeline groups.
    assert render(view) =~ "Auth header"
  end

  test "the Caller filter matches the exchange's caller by name or key", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&caller=partner%20a|svc-")

    await(view, &(&1 =~ "shop-alpha.example.test/cart" and &1 =~ "shop-alpha.example.test/pay"))
    refute render(view) =~ "login-beta.example.test"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&caller=subject:")

    await(view, &(&1 =~ "shop-alpha.example.test/pay"))
    refute render(view) =~ "shop-alpha.example.test/cart"
  end

  test "the tree groups by caller and usage plan", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @all_path <> "&search_view=tree&search_group_by=caller,plan"
      )

    await(view, &(&1 =~ "Partner A"))
    assert has_element?(view, "#search-remove-group-key-caller")
    assert has_element?(view, "#search-remove-group-key-plan")
    html = render(view)
    assert html =~ "svc-reports"
    assert html =~ "(not signed in)"
  end

  test "the timeline offers this type's four graphs and refuses HTTP's", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @all_path)
    await(view, &(&1 =~ "login-beta.example.test"))

    for graph <- ~w(processing_time response_time step_reductions executions) do
      render_click(view, "switch_timeline_graph", %{"graph" => graph})
      assert assert_patch(view) =~ "timeline_graph=#{graph}"
      assert_push_event(view, "timeline:init", %{graph_type: ^graph})
    end

    render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
    refute_patched(view)
  end

  describe "advanced mode" do
    test "a processing time condition in milliseconds narrows the rows", ctx do
      query = tree([%{"field" => "step_time_us", "operator" => "gte", "value" => "0.3"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(query))

      await(view, &(&1 =~ "shop-alpha.example.test/cart"))
      refute render(view) =~ "login-beta.example.test"
    end

    test "Caller and Usage Plan conditions match the copied caller", ctx do
      query = tree([%{"field" => "caller", "operator" => "not_contains", "value" => "partner"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(query))

      # Negated, the execution of no caller stays.
      await(view, &(&1 =~ "login-beta.example.test" and &1 =~ "shop-alpha.example.test/pay"))
      refute render(view) =~ "shop-alpha.example.test/cart"

      query = tree([%{"field" => "usage_plan", "operator" => "eq", "value" => "Gold partners"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(query))

      await(view, &(&1 =~ "shop-alpha.example.test/cart"))
      html = render(view)
      refute html =~ "shop-alpha.example.test/pay"
      refute html =~ "login-beta.example.test"
    end

    test "a new condition starts on URL", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(tree([])))

      view |> element("button", "+ Add Condition") |> render_click()
      path = assert_patch(view)

      %{"advanced_query" => encoded} =
        path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      {:ok, decoded} = QueryEncoder.decode(encoded)
      assert [%{"field" => "original_url"}] = decoded["conditions"]
      assert has_element?(view, "#advanced-search-tab select option[value=step_time_us]")
      assert has_element?(view, "#advanced-search-tab select option[value=pipeline_revision]")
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
    "/search?search_type=pipeline_executions&search_tab=advanced&time_range=60&advanced_query=" <>
      URI.encode_www_form(QueryEncoder.encode(query))
  end

  # Results and the scan status land asynchronously.
  defp await(view, pred, tries \\ 150) do
    cond do
      pred.(render(view)) ->
        :ok

      tries == 0 ->
        flunk("the page never showed what the test waited for")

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

  defp input_value(view, name) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="#{name}"]|)
    |> Floki.attribute("value")
    |> List.first()
  end
end
