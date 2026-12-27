defmodule AlterneraWeb.TestsListIgnoreRulesTest do
  @moduledoc """
  The Tests list's diff modal and its ignore rules: body ignore toggles and
  paths, skipped and ignored headers, staleness findings, Edit Test and the
  ignore path suggestions. Split from `AlterneraWeb.TestsListTabTest` so
  that ExUnit runs the parts side by side; the setup and helpers are
  `AlterneraWeb.TestsListTabHelpers`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraWeb.TestsListTabHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestUpdateCandidate

  setup :setup_tests_list_tab

  describe "body ignore toggles in diff modal" do
    test "toggling Whitespace persists ignore_whitespace on the test", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant, %{update_available: true})

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "  {\n-   \"ok\": true\n+     \"ok\": true\n  }",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      assert render(view) =~ ~s(phx-value-ignore-type="whitespace")

      view
      |> element(
        ~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="whitespace"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.ignored_diff_patterns["body"]["ignore_whitespace"] == true

      # Toggling again clears it
      view
      |> element(
        ~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="whitespace"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.ignored_diff_patterns["body"]["ignore_whitespace"] == false
    end
  end

  describe "body ignore paths in the diff modal" do
    # The path input has two submit buttons: per-test and tenant-wide. The
    # tenant one carries `scope=tenant` as the form submitter so both share the
    # single input the operator typed into.
    defp create_test_with_body_candidate(tenant) do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_text_body: ~s({"name":"a","DtOk":"2026-08-25T18:42:10Z"}),
          response_content_type: "application/json"
        })

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"body" => "changed"},
            response_diff: """
            - "DtOk": "2026-08-25T18:42:10Z"
            + "DtOk": "2026-08-25T18:38:22Z"
            """,
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {test_record, candidate}
    end

    defp open_body_diff(view, test_record, candidate) do
      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()
    end

    test "Ignore Path writes the rule to the test only", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      view
      |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "$.DtOk"})
      |> render_submit()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      reloaded_tenant = Ash.get!(Tenant, tenant.id, authorize?: false)

      assert [%{"path" => "$.DtOk"}] =
               get_in(reloaded.ignored_diff_patterns, ["body", "ignored_field_patterns"])

      assert get_in(reloaded_tenant.ignored_diff_patterns || %{}, [
               "body",
               "ignored_field_patterns"
             ]) in [nil, []]
    end

    test "Ignore Path for all tests writes the rule to the tenant", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      assert has_element?(view, ~s(button[name="scope"][value="tenant"])),
             "the tenant-wide button must be offered to a tenant admin"

      view
      |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "$.DtOk"})
      |> render_submit(%{"scope" => "tenant"})

      reloaded_tenant = Ash.get!(Tenant, tenant.id, authorize?: false)
      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)

      assert [%{"path" => "$.DtOk"}] =
               get_in(reloaded_tenant.ignored_diff_patterns, ["body", "ignored_field_patterns"])

      # Tenant scope must not also pin the rule onto this one mock.
      assert get_in(reloaded.ignored_diff_patterns || %{}, ["body", "ignored_field_patterns"]) in [
               nil,
               []
             ]
    end

    test "a tenant-wide path is shown in the modal, tagged and not removable here",
         %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      html =
        view
        |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "$.DtOk"})
        |> render_submit(%{"scope" => "tenant"})

      assert html =~ "all tests",
             "a tenant-wide path must be visible here, or the click looks like a no-op"

      # It is the tenant's rule, not this mock's: no per-test remove button for it.
      refute has_element?(
               view,
               ~s(button[phx-click="remove_body_ignore_path"][phx-value-path="$.DtOk"])
             )
    end

    test "an empty path is refused for both scopes", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      view
      |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "   "})
      |> render_submit(%{"scope" => "tenant"})

      reloaded_tenant = Ash.get!(Tenant, tenant.id, authorize?: false)

      assert get_in(reloaded_tenant.ignored_diff_patterns || %{}, [
               "body",
               "ignored_field_patterns"
             ]) in [nil, []]
    end
  end

  describe "skip/unskip header in diff modal" do
    test "skipping a header hides Ignore buttons and shows Include", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      # Before skip: Ignore and Skip buttons visible
      assert html =~ "phx-click=\"ignore_single_header\""
      assert html =~ "phx-click=\"skip_header\""

      # Skip the connection header
      view
      |> element(~s(button[phx-click="skip_header"][phx-value-header-name="connection"]))
      |> render_click()

      html = render(view)
      # After skip: Include button visible, Ignore buttons hidden for that header
      assert html =~ "phx-click=\"unskip_header\""
      # The skipped header row should be muted
      assert has_element?(view, ~s([data-header-row="connection"][data-muted="true"]))
    end

    test "unskipping a header restores Ignore and Skip buttons", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      # Skip then unskip
      view
      |> element(~s(button[phx-click="skip_header"][phx-value-header-name="connection"]))
      |> render_click()

      view
      |> element(~s(button[phx-click="unskip_header"][phx-value-header-name="connection"]))
      |> render_click()

      html = render(view)
      # After unskip: Ignore and Skip buttons should be back
      assert html =~ "phx-click=\"ignore_single_header\""
      assert html =~ "phx-click=\"skip_header\""
    end
  end

  describe "ignore/unignore header events" do
    test "ignore_single_header adds header to test ignore list", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "Review Changes"
      assert html =~ "x-request-id"

      # Click ignore on x-request-id
      view
      |> element(
        ~s(button[phx-click="ignore_single_header"][phx-value-header-name="x-request-id"])
      )
      |> render_click()

      html = render(view)
      # Should now show as ignored with unignore button
      assert html =~ "ignored (test)"
      assert html =~ "Unignore for this test"
    end

    test "unignore_header_for_test removes header from test ignore list", %{
      conn: conn,
      tenant: tenant
    } do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}]
            }
          }
        })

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
              # Keeps the section unresolved, so the modal stays open.
              "x-other" => %{"change" => "added", "value" => "1"}
            },
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (test)"

      # Click unignore
      view
      |> element(
        ~s(button[phx-click="unignore_header_for_test"][phx-value-header-name="x-request-id"])
      )
      |> render_click()

      html = render(view)
      # Should no longer be ignored - should show the normal Ignore button
      refute html =~ "ignored (test)"
      assert html =~ "phx-click=\"ignore_single_header\""
    end

    test "ignore_header_for_tenant adds to tenant ignore list and updates UI", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      # Click "Ignore for all tests" for connection header
      view
      |> element(
        ~s(button[phx-click="ignore_header_for_tenant"][phx-value-header-name="connection"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (all tests)"
      assert html =~ "Unignore for all tests"
    end

    test "unignore_header_for_tenant removes from tenant ignore list", %{
      conn: conn,
      tenant: tenant
    } do
      # Set up tenant-level ignore
      Tenant.update(
        tenant,
        %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}]
            }
          }
        },
        authorize?: false
      )

      test_record =
        create_test_record(tenant, %{
          update_available: true
        })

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
              # Keeps the section unresolved, so the modal stays open.
              "x-other" => %{"change" => "added", "value" => "1"}
            },
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (all tests)"

      # Click unignore for tenant
      view
      |> element(
        ~s(button[phx-click="unignore_header_for_tenant"][phx-value-header-name="x-request-id"])
      )
      |> render_click()

      html = render(view)
      refute html =~ "ignored (all tests)"
      assert html =~ "phx-click=\"ignore_single_header\""
    end
  end

  describe "staleness findings and pairing explanation (032 part 2)" do
    # A body-drift finding: response_diff/headers_diff/status carry nothing,
    # everything the UI shows lives in diff_summary.
    defp drift_summary(overrides) do
      Map.merge(
        %{
          "comparison" => "body_drift",
          "recorded_paths" => 41,
          "sampled" => 50,
          "window_hours" => 24,
          "paths_added" => %{"$.customer.vat_id" => 14},
          "paths_removed" => %{"$.legacy_ref" => 50},
          "map_guarded" => []
        },
        overrides
      )
    end

    defp drift_candidate_for(tenant, test_record, summary_overrides \\ %{}) do
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 1.0,
          diff_summary: drift_summary(summary_overrides),
          response_diff: nil,
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp drift_test_record(tenant) do
      create_test_record(tenant, %{
        update_available: true,
        response_content_type: "application/json",
        response_headers: %{"content-type" => "application/json"}
      })
    end

    test "a pending body-drift finding renders in the row as endpoint drift", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      expand_test_row(view, test_record.id)

      assert has_element?(view, "#drift-finding-#{candidate.id}")

      html = render(view)
      assert html =~ "Endpoint drift"
      assert html =~ "1 added / 1 removed"
      # Not the generic adoptable-candidate chips.
      refute html =~ "Changes:"
    end

    test "the drift review modal shows counts, window, exchange link, Dismiss — and no Accept",
         %{conn: conn, tenant: tenant} do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#drift-review-#{candidate.id}")

      html = render(view)
      # Added and removed paths with "n of sampled" counts.
      assert html =~ "$.customer.vat_id"
      assert html =~ "14 of 50"
      assert html =~ "$.legacy_ref"
      assert html =~ "50 of 50"
      # The window the evidence was collected over.
      assert html =~ "last 24h"

      # Representative exchange link.
      assert has_element?(
               view,
               ~s(a[href="/search?exchange_id=#{candidate.exchange_id}"]) <>
                 ~s([data-workbench-open="exchange:#{candidate.exchange_id}"])
             )

      # Dismiss is offered; findings are never adoptable, so the apply-all
      # button (labeled "Update mock with all changes") must not be.
      assert has_element?(view, ~s(button[phx-click="dismiss_update"]))
      refute has_element?(view, ~s(button[phx-click="apply_update"]))
      refute html =~ "Update mock with all changes"

      # This fixture's representative exchange does not exist, so the §5.7
      # override has nothing to copy and must not be offered — but the link to
      # the evidence stays reachable (asserted above).
      refute has_element?(view, ~s(button[phx-click="apply_drift_sample"]))
      assert html =~ "aged out of retention"

      # Opening the modal must not silently resolve the finding.
      reloaded =
        Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)

      assert is_nil(reloaded.dismissed_at)
      assert is_nil(reloaded.applied_at)
    end

    test "a low-sample drift finding says so prominently", %{conn: conn, tenant: tenant} do
      test_record = drift_test_record(tenant)

      candidate =
        drift_candidate_for(tenant, test_record, %{
          "sampled" => 2,
          "paths_added" => %{"$.customer.vat_id" => 2},
          "paths_removed" => %{}
        })

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#drift-low-sample-notice")
      assert render(view) =~ "based on 2 responses"
    end

    test "the per-path ignore shortcut persists a body ignore rule on the test", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      view = open_diff_modal(conn, test_record, candidate)

      view
      |> element(~s(button[phx-click="add_body_ignore_path"][phx-value-path="$.customer.vat_id"]))
      |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      patterns = get_in(reloaded.ignored_diff_patterns, ["body", "ignored_field_patterns"]) || []

      assert Enum.any?(patterns, fn p -> p["path"] == "$.customer.vat_id" end)
    end

    test "a regular candidate with match metadata renders the pairing explanation and volatile chips",
         %{conn: conn, tenant: tenant} do
      test_record = drift_test_record(tenant)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{
              "content_type" => "json",
              "match" => %{
                "conditions" => ["method", "url", "request_body_json"],
                "query_identity" => "equal",
                "body_identity" => "json_equal",
                "dimensions" => %{"method" => 1.0, "path" => 1.0}
              },
              "volatile_paths" => ["$.data.requestId"]
            },
            response_diff: "- {\"a\":1}\n+ {\"a\":2}",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#candidate-match-explanation")

      html = render(view)
      assert html =~ "method"
      assert html =~ "request_body_json"
      assert html =~ "identical query parameters"
      assert html =~ "JSON-equal request body"

      # The volatile path is pre-flagged as an ignore-shortcut chip.
      assert has_element?(view, "#volatile-path-chips")

      assert has_element?(
               view,
               ~s(#volatile-path-chips button[phx-click="add_body_ignore_path"][phx-value-path="$.data.requestId"])
             )

      # Once ignored, the path is no longer suggested.
      view
      |> element(~s(#volatile-path-chips button[phx-value-path="$.data.requestId"]))
      |> render_click()

      refute has_element?(view, "#volatile-path-chips")
    end

    test "the body diff marks lines an ignore rule covers, and skips covered volatile paths",
         %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.meta.ts"}]}
          }
        })

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{
              "content_type" => "json",
              "volatile_paths" => ["$.meta.ts"]
            },
            response_diff:
              Enum.join(
                [
                  "  {",
                  "    \"meta\": {",
                  "-     \"ts\": 1,",
                  "+     \"ts\": 2,",
                  "    },",
                  "-   \"price\": 10",
                  "+   \"price\": 12",
                  "  }"
                ],
                "\n"
              ),
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, test_record, candidate)
      html = render(view)

      assert html =~ ~r/line-through[^>]*>-\s+&quot;ts&quot;: 1,<span[^>]*>ignored/
      refute html =~ ~r/line-through[^>]*>-\s+&quot;price&quot;/
      refute has_element?(view, "#volatile-path-chips")

      # The one uncovered change is offered by its full path.
      assert has_element?(view, ~s(#uncovered-path-chips button[phx-value-path="$.price"]))
      refute has_element?(view, ~s(#uncovered-path-chips button[phx-value-path="$.meta.ts"]))

      view
      |> element(~s(#uncovered-path-chips button[phx-value-path="$.price"]))
      |> render_click()

      refute has_element?(view, "#uncovered-path-chips")
      assert render(view) =~ "Nothing left to review"
    end

    test "a regular candidate without match metadata renders as before", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "- {\"a\":1}\n+ {\"a\":2}",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, test_record, candidate)

      html = render(view)
      assert html =~ "Body Changed"
      refute has_element?(view, "#candidate-match-explanation")
      refute has_element?(view, "#volatile-path-chips")
    end
  end

  describe "Edit Test button in the review modal" do
    test "the review modal offers Edit Test, which opens the editor in the Workbench", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#diff-modal-edit-test")

      view
      |> element("#diff-modal-edit-test")
      |> render_click()

      item = "test:#{test_record.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "Edit Test is present on a body-drift finding modal", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#drift-review-#{candidate.id}")
      assert has_element?(view, "#diff-modal-edit-test")
    end
  end

  describe "ignore path suggestions in the diff modal" do
    # The "Ignore Path" input completes (SuggestInput hook, `data-suggestions`)
    # from the compared bodies' JSON key-paths: changed ones first,
    # already-ignored ones left out.
    defp suggestion_candidate(tenant) do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          response_text_body:
            ~s({"latitude":59.3,"longitude":18.0,"current":{"time":"10:00","temp":5}}),
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.current.temp"}]}
          }
        })

      exchange =
        Alternera.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://api.example.com/api/test",
          status_code: 200,
          request_headers: %{"host" => "api.example.com"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body:
            ~s({"latitude":59.3,"longitude":18.1,"current":{"time":"10:15","temp":6}}),
          response_content_type: "application/json",
          response_time_us: 1000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: exchange.id,
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "- {}\n+ {}",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {test_record, candidate}
    end

    # The list the SuggestInput hook reads off the input.
    defp suggestions(view) do
      view
      |> element("#body-ignore-path-input")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-suggestions")
      |> case do
        [json] -> Jason.decode!(json)
        [] -> []
      end
    end

    test "offers the changed paths first and leaves out ignored ones",
         %{conn: conn, tenant: tenant} do
      {test_record, candidate} = suggestion_candidate(tenant)
      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, ~s(#body-ignore-path-input[phx-hook$=".SuggestInput"]))
      assert has_element?(view, "#body-ignore-path-input-suggestions")

      # Changed paths, sorted, ahead of the unchanged ones.
      assert ["$.current.time", "$.longitude" | rest] = suggestions(view)
      assert "$.current" in rest
      assert "$.latitude" in rest

      # Already covered by the test's own rule.
      refute "$.current.temp" in suggestions(view)
    end

    test "a path added through the form drops out of the suggestions",
         %{conn: conn, tenant: tenant} do
      {test_record, candidate} = suggestion_candidate(tenant)
      view = open_diff_modal(conn, test_record, candidate)

      assert "$.longitude" in suggestions(view)

      view
      |> form("#body-ignore-path-form", %{"path" => "$.longitude"})
      |> render_submit()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)

      assert "$.longitude" in Enum.map(
               get_in(reloaded.ignored_diff_patterns, ["body", "ignored_field_patterns"]),
               & &1["path"]
             )

      refute "$.longitude" in suggestions(view)
      assert "$.current.time" in suggestions(view)
    end

    test "a tenant-wide path is not offered either", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = suggestion_candidate(tenant)
      view = open_diff_modal(conn, test_record, candidate)

      view
      |> form("#body-ignore-path-form", %{"path" => "$.current"})
      |> render_submit(%{"scope" => "tenant"})

      refute "$.current" in suggestions(view)
      refute "$.current.time" in suggestions(view)
      assert "$.longitude" in suggestions(view)
    end
  end
end
