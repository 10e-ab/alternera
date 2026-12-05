defmodule AlterneraWeb.TestsListTabHelpers do
  @moduledoc """
  The setup and helpers of the Tests list tab tests
  (`AlterneraWeb.TestsListTabTest`, `AlterneraWeb.TestsListReviewTest` and
  `AlterneraWeb.TestsListIgnoreRulesTest`). The tests live in three files
  so that ExUnit runs them side by side: one module's tests run one after
  another.
  """

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestUpdateCandidate

  @endpoint AlterneraWeb.Endpoint

  def setup_tests_list_tab(%{conn: conn}) do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    {:ok, conn: conn, tenant: tenant, user: user}
  end

  def create_test_record(tenant, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      name: "Test Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      response_text_body: ~s({"ok": true}),
      conditions: %{
        "0" => %{"type" => "method", "value" => "GET"},
        "1" => %{"type" => "path", "pattern" => "/api/test", "operator" => "matches"}
      }
    }

    attrs = Map.merge(default_attrs, attrs)

    Test
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  def create_test_execution(tenant, test, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      test_id: test.id,
      execution_type: :mock,
      execution_result: :success,
      match_type: :conditions,
      matched_conditions: %{"method" => "GET"},
      triggered_by: :manual,
      matching_duration_us: 5_000,
      execution_duration_us: 10_000
    }

    attrs = Map.merge(default_attrs, attrs)

    TestExecution
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Use the main-row-content div (not the collapse button) for expand clicks
  def expand_test_row(view, test_id) do
    view
    |> element(~s([data-row-id="#{test_id}"] div.main-row-content))
    |> render_click()
  end

  # Collapsing is the same row-header click as expanding (the dedicated
  # Collapse button was removed from expanded views)
  def collapse_test_row(view, test_id) do
    expand_test_row(view, test_id)
  end

  # The list in table view, the test's row expanded, and the candidate's
  # diff modal opened from it.
  def open_diff_modal(conn, test_record, candidate) do
    {:ok, view, _html} = live(conn, "/tests?tests_view=table")
    expand_test_row(view, test_record.id)

    view
    |> element(
      ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
    )
    |> render_click()

    view
  end

  def create_test_with_update_candidate(tenant) do
    test_record =
      create_test_record(tenant, %{
        update_available: true
      })

    # Create an update candidate with header diff
    candidate =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"headers" => "changed"},
          response_diff: "",
          headers_diff: %{
            "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
            "connection" => %{"change" => "added", "new" => "keep-alive"}
          },
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {test_record, candidate}
  end
end
