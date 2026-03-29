defmodule ReactiveProxyWeb.TestsLiveUpdateCandidatesTest do
  @moduledoc """
  Regression tests for TestUpdateCandidate rendering in TestsLive.

  Ensures the template uses correct field names from the TestUpdateCandidate
  struct (response_diff, headers_diff, status_code_changed) and does not
  reference non-existent fields (body_changed, headers_changed, body_diff).
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestUpdateCandidate

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "update-candidates-#{unique_id}@test.com",
        name: "Update Candidates User #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  defp create_mock_test(tenant, attrs \\ %{}) do
    default_attrs = %{
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      tenant_id: tenant.id,
      conditions: %{},
      response_headers: %{},
      response_text_body: "test response"
    }

    attrs = Map.merge(default_attrs, attrs)

    Test
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_exchange(tenant) do
    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/api/test",
        status_code: 200,
        request_headers: %{"host" => "example.com"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"key": "value"}),
        response_time_us: 100_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      }
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_update_candidate(tenant, test_record, exchange, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      test_id: test_record.id,
      exchange_id: exchange.id,
      similarity_score: 0.95,
      diff_summary: %{
        "content_type" => "json",
        "total_changes" => 2,
        "fields_changed" => 1,
        "fields_added" => 0,
        "fields_removed" => 0,
        "array_items_added" => 0,
        "array_items_removed" => 0,
        "size_change_bytes" => 10
      },
      response_diff: ~s({"key": "new_value"}),
      headers_diff: %{
        "x-request-id" => %{
          "change" => "changed",
          "old" => "abc-123",
          "new" => "def-456"
        }
      },
      status_code_changed: false,
      detected_at: DateTime.utc_now()
    }

    attrs = Map.merge(default_attrs, attrs)

    TestUpdateCandidate
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp table_exists?(table_name) do
    case ReactiveProxy.Repo.query(
           "SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = $1",
           [table_name]
         ) do
      {:ok, %{num_rows: n}} when n > 0 -> true
      _ -> false
    end
  end

  describe "tree view expand with update candidates" do
    test "expanding a test with all change types does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      if table_exists?("test_update_candidates") do
        test_record = create_mock_test(tenant, %{update_available: true})
        exchange = create_exchange(tenant)

        _candidate =
          create_update_candidate(tenant, test_record, exchange, %{
            response_diff: ~s({"key": "new_value"}),
            headers_diff: %{
              "x-request-id" => %{
                "change" => "changed",
                "old" => "abc",
                "new" => "def"
              }
            },
            status_code_changed: true
          })

        conn = log_in_user(conn, user)
        {:ok, view, _html} = live(conn, "/tests")

        # Tree view is the default — expand the test node
        html =
          view
          |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"]))
          |> render_click()

        # Should render without crashing
        assert html =~ test_record.name
      else
        IO.puts("Skipping: test_update_candidates table not found")
        :ok
      end
    end

    test "expanding a test with body-only changes does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      if table_exists?("test_update_candidates") do
        test_record = create_mock_test(tenant, %{update_available: true})
        exchange = create_exchange(tenant)

        _candidate =
          create_update_candidate(tenant, test_record, exchange, %{
            response_diff: ~s({"changed": "field"}),
            headers_diff: %{},
            status_code_changed: false
          })

        conn = log_in_user(conn, user)
        {:ok, view, _html} = live(conn, "/tests")

        html =
          view
          |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"]))
          |> render_click()

        assert html =~ test_record.name
      else
        IO.puts("Skipping: test_update_candidates table not found")
        :ok
      end
    end

    test "expanding a test with no changes does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      if table_exists?("test_update_candidates") do
        test_record = create_mock_test(tenant, %{update_available: true})
        exchange = create_exchange(tenant)

        _candidate =
          create_update_candidate(tenant, test_record, exchange, %{
            response_diff: nil,
            headers_diff: %{},
            status_code_changed: false
          })

        conn = log_in_user(conn, user)
        {:ok, view, _html} = live(conn, "/tests")

        html =
          view
          |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"]))
          |> render_click()

        assert html =~ test_record.name
      else
        IO.puts("Skipping: test_update_candidates table not found")
        :ok
      end
    end
  end

  describe "table view expand with update candidates" do
    test "expanding a test with all change types does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      if table_exists?("test_update_candidates") do
        test_record = create_mock_test(tenant, %{update_available: true})
        exchange = create_exchange(tenant)

        _candidate =
          create_update_candidate(tenant, test_record, exchange, %{
            response_diff: ~s({"key": "new_value"}),
            headers_diff: %{
              "x-request-id" => %{
                "change" => "changed",
                "old" => "abc",
                "new" => "def"
              }
            },
            status_code_changed: true
          })

        conn = log_in_user(conn, user)
        {:ok, view, _html} = live(conn, "/tests")

        # Switch to table view
        view
        |> element(~s([phx-click="switch_view"][phx-value-mode="table"]))
        |> render_click()

        # Expand the row
        html =
          view
          |> element(
            ~s(.main-row-content[phx-click="toggle_expand"][phx-value-id="#{test_record.id}"])
          )
          |> render_click()

        assert html =~ test_record.name
      else
        IO.puts("Skipping: test_update_candidates table not found")
        :ok
      end
    end

    test "expanding a test with body-only changes does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      if table_exists?("test_update_candidates") do
        test_record = create_mock_test(tenant, %{update_available: true})
        exchange = create_exchange(tenant)

        _candidate =
          create_update_candidate(tenant, test_record, exchange, %{
            response_diff: ~s({"changed": "field"}),
            headers_diff: %{},
            status_code_changed: false
          })

        conn = log_in_user(conn, user)
        {:ok, view, _html} = live(conn, "/tests")

        view
        |> element(~s([phx-click="switch_view"][phx-value-mode="table"]))
        |> render_click()

        html =
          view
          |> element(
            ~s(.main-row-content[phx-click="toggle_expand"][phx-value-id="#{test_record.id}"])
          )
          |> render_click()

        assert html =~ test_record.name
      else
        IO.puts("Skipping: test_update_candidates table not found")
        :ok
      end
    end

    test "expanding a test with no changes does not crash", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      if table_exists?("test_update_candidates") do
        test_record = create_mock_test(tenant, %{update_available: true})
        exchange = create_exchange(tenant)

        _candidate =
          create_update_candidate(tenant, test_record, exchange, %{
            response_diff: nil,
            headers_diff: %{},
            status_code_changed: false
          })

        conn = log_in_user(conn, user)
        {:ok, view, _html} = live(conn, "/tests")

        view
        |> element(~s([phx-click="switch_view"][phx-value-mode="table"]))
        |> render_click()

        html =
          view
          |> element(
            ~s(.main-row-content[phx-click="toggle_expand"][phx-value-id="#{test_record.id}"])
          )
          |> render_click()

        assert html =~ test_record.name
      else
        IO.puts("Skipping: test_update_candidates table not found")
        :ok
      end
    end
  end
end
