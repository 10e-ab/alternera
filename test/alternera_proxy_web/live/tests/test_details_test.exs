defmodule AlterneraProxyWeb.Tests.TestDetailsTest do
  @moduledoc """
  A test's expanded row on /tests (`TestsListTab.test_details/1`): what it
  matches in one line, its actions as buttons and as a menu, what needs
  attention, what a mock answers, the last day's runs per hour (from
  `Testing.TestActivity`) and its newest runs with the outcome in words.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestActivity

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    mock =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Orders mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 201,
          response_content_type: "application/json",
          response_text_body: ~s({"ok": true}),
          response_delay_ms: 300,
          conditions: %{
            "0" => %{"type" => "path", "pattern" => "/orders", "operator" => "matches"},
            "1" => %{"type" => "method", "value" => "POST"}
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, mock: mock}
  end

  # An execution `seconds_ago`, written directly so its UUIDv7 id carries the
  # time, as the partitioned table reads it.
  defp execution(tenant, test, seconds_ago, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)
    id = UUIDv7.from_datetime(at)

    Repo.insert_all("test_executions", [
      Map.merge(
        %{
          id: Ecto.UUID.dump!(id),
          tenant_id: Ecto.UUID.dump!(tenant.id),
          test_id: Ecto.UUID.dump!(test.id),
          execution_type: "mock",
          execution_result: "success",
          match_type: "conditions",
          triggered_by: "manual",
          request_snapshot: %{"method" => "POST", "path" => "/orders/7"},
          matching_duration_us: 200,
          execution_duration_us: 1_300,
          inserted_at: DateTime.to_naive(at)
        },
        attrs
      )
    ])

    id
  end

  defp open(conn, test) do
    {:ok, view, _html} = live(conn, "/tests?tests_view=table")

    view
    |> element(~s([data-row-id="#{test.id}"] div.main-row-content))
    |> render_click()

    view
  end

  test "the panel says what the test matches and answers, with its actions", ctx do
    view = open(ctx.conn, ctx.mock)
    id = ctx.mock.id

    # Method before path, whatever order the conditions were stored in.
    assert has_element?(
             view,
             "#test-details-matches-#{id}",
             "Method = POST · Path matches /orders"
           )

    assert has_element?(view, "#test-details-does-#{id}", "201 · application/json")
    assert has_element?(view, "#test-details-does-#{id}", "after 300 ms")

    assert has_element?(view, "#test-details-edit-#{id}", "Edit")
    # On/off is the row's switch, not one of the panel's actions.
    refute has_element?(view, "#test-details-toggle-#{id}")
    assert has_element?(view, "#test-details-delete-#{id}", "Delete")

    # The same actions in a menu, shown instead where the panel is narrow.
    for key <- ~w(edit delete) do
      assert has_element?(view, "#actions_dropdown_#{id} #test-menu-#{key}-#{id}")
    end

    refute has_element?(view, "#test-attention-#{id}")
    assert has_element?(view, "#copy-test-id-#{id}")
  end

  test "the newest runs say Passed or Failed in words, with the reason and request", ctx do
    passed = execution(ctx.tenant, ctx.mock, 120)

    # Now: the latest result counts only runs since the test was saved.
    failed =
      execution(ctx.tenant, ctx.mock, 0, %{
        execution_result: "failure",
        failure_reason: "Status mismatch: expected 201, got 500"
      })

    view = open(ctx.conn, ctx.mock)
    row = "#test-recent-#{ctx.mock.id}-execution-"

    assert has_element?(view, row <> passed, "Passed")
    assert has_element?(view, row <> passed, "POST /orders/7")
    assert has_element?(view, row <> passed, "1.5 ms")
    assert has_element?(view, row <> failed, "Failed")
    assert has_element?(view, row <> failed, "Status mismatch: expected 201, got 500")
    assert has_element?(view, "#test-recent-#{ctx.mock.id}-open-#{failed}", "Open")

    # The latest run failed: said at the top, with a way to it.
    assert has_element?(
             view,
             "#test-attention-failing-#{ctx.mock.id}",
             "The latest run failed."
           )
  end

  test "the last day's runs are counted per hour, and older ones left out", ctx do
    execution(ctx.tenant, ctx.mock, 30)
    execution(ctx.tenant, ctx.mock, 31, %{execution_result: "error"})
    execution(ctx.tenant, ctx.mock, 7_200, %{execution_result: "failure"})
    execution(ctx.tenant, ctx.mock, 90_000)

    view = open(ctx.conn, ctx.mock)
    day = "#test-day-#{ctx.mock.id}"

    # Tiles: the number, then its label (with the pass rate).
    assert has_element?(view, "#{day}-total div", "3")
    assert has_element?(view, "#{day}-total", "runs")
    assert has_element?(view, "#{day}-passed div", "1")
    assert has_element?(view, "#{day}-passed", "33%")
    assert has_element?(view, "#{day}-failed div", "2")
    assert has_element?(view, "#{day}-bars")
  end

  test "a day without a run says so instead of three zeros", ctx do
    view = open(ctx.conn, ctx.mock)
    day = "#test-day-#{ctx.mock.id}"

    assert has_element?(view, "#{day}-none", "No runs in the last 24 hours.")
    refute has_element?(view, "#{day}-total")
  end

  describe "TestActivity.hourly/3" do
    test "puts each run in its hour, the current hour last", ctx do
      execution(ctx.tenant, ctx.mock, 10)
      execution(ctx.tenant, ctx.mock, 11, %{execution_result: "timeout"})
      execution(ctx.tenant, ctx.mock, 3 * 3600 + 10)

      assert {:ok, %{buckets: buckets, total: 3, passed: 2, failed: 1}} =
               TestActivity.hourly(ctx.tenant.id, ctx.mock.id)

      assert length(buckets) == 24
      assert buckets |> Enum.map(& &1.total) |> Enum.sum() == 3
      # The two recent runs sit in the current hour (or the one before, a
      # few seconds into a new hour).
      assert buckets |> Enum.take(-2) |> Enum.map(& &1.failed) |> Enum.sum() == 1
    end

    test "a test with no run has 24 empty hours", ctx do
      assert {:ok, %{total: 0, buckets: buckets}} =
               TestActivity.hourly(ctx.tenant.id, ctx.mock.id)

      assert Enum.all?(buckets, &(&1.total == 0))
    end
  end
end
