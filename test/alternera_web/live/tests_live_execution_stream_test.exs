defmodule AlterneraWeb.TestsLiveExecutionStreamTest do
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.StreamTypes
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp create_mock(tenant) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Live Counter Mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: ~s({"ok": true}),
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/live", "operator" => "matches"}
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_execution(tenant, test, result) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: :mock,
        execution_result: result,
        match_type: :conditions
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The parent coalesces executions before handing them to the list component,
  # so the row cannot be asserted on the very first render after the broadcast.
  defp wait_until(view, fun, attempts \\ 60) do
    html = render(view)

    cond do
      fun.(html) -> html
      attempts > 0 -> Process.sleep(50) && wait_until(view, fun, attempts - 1)
      true -> flunk("row never picked up the execution")
    end
  end

  describe "live execution counters" do
    test "a served mock refreshes the row's count and error badge", %{
      conn: conn,
      tenant: tenant
    } do
      mock = create_mock(tenant)

      {:ok, view, _html} = live(conn, "/tests")
      # The list is read on the socket after the first render.
      html = render(view)

      assert html =~ mock.name
      refute html =~ "View latest execution details"

      record_execution(tenant, mock, :error)

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "tenant:#{tenant.id}:tests",
        {:test_execution, mock.id, :error}
      )

      html = wait_until(view, &(&1 =~ "View latest execution details"))

      # The review button is derived from the loaded rows, so it has to appear
      # without a page reload too.
      assert html =~ "Review 1 failure"
    end

    test "a tab switch inside the flush window never feeds another tab", %{
      conn: conn,
      tenant: tenant
    } do
      mock = create_mock(tenant)

      {:ok, view, _html} = live(conn, "/tests")

      record_execution(tenant, mock, :error)

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "tenant:#{tenant.id}:tests",
        {:test_execution, mock.id, :error}
      )

      # Leaving the tab before the batch flushes: the ids were queued for the
      # mocks list and must not be handed to the probes list's component. The
      # flush lands while the probes tab is up.
      render_click(view, "select_tab", %{"tab" => "executions"})
      assert_patch(view)
      Process.sleep(500)
      assert render(view) =~ "Executions"

      # Coming back reloads the counts from the database, so nothing observed
      # while away is lost.
      render_click(view, "select_tab", %{"tab" => "mocks_spies"})
      assert_patch(view)
      wait_until(view, &(&1 =~ "View latest execution details"))
    end

    test "a staleness result refreshes the updates button", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant)

      {:ok, view, html} = live(conn, "/tests")

      refute html =~ "Review 1 update"

      mock
      |> Ash.Changeset.for_update(:update, %{update_available: true}, authorize?: false)
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      # The button counts pending candidates, so the check leaves one.
      Alternera.Testing.TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: mock.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"content_type" => "json"},
          response_diff: "- a\n+ b",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "tenant:#{tenant.id}:tests",
        {:staleness_check_complete, mock.id, %{candidates_created: 1}}
      )

      wait_until(view, &(&1 =~ "Review 1 update"))
    end
  end

  test "the sidebar's quick filters on Executions set the Result filter, live counts included",
       ctx do
    test = create_mock(ctx.tenant)
    ok = record_execution(ctx.tenant, test, :success)
    failed = record_execution(ctx.tenant, test, :failure)
    record_execution(ctx.tenant, test, :timeout)

    {:ok, view, _html} = live(ctx.conn, "/tests?tests_tab=executions")

    count? = &has_element?(view, "#test-executions-quick-#{&1} .tabular-nums", "#{&2}")
    assert count?.("all", 3)
    assert count?.("failure", 1)
    assert count?.("error", 0)
    assert count?.("timeout", 1)

    view |> element("#test-executions-quick-failure") |> render_click()
    assert assert_patch(view) =~ "tests_result=failure"
    assert has_element?(view, "#test-executions-quick-failure[aria-pressed=true]")
    assert has_element?(view, "#test-executions-table [data-row-id='#{failed.id}']")
    refute has_element?(view, "#test-executions-table [data-row-id='#{ok.id}']")
    assert count?.("all", 3)

    late = record_execution(ctx.tenant, test, :error)

    send(
      view.pid,
      {:stream_batch, StreamTypes.test_executions(ctx.tenant.id),
       %{messages: [{:test_execution, late}], count: 1, timestamp: 0, dropped: 0}}
    )

    assert_eventually(fn ->
      assert count?.("error", 1)
      assert count?.("all", 4)
    end)
  end
end
