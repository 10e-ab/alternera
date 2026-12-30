defmodule AlterneraWeb.TestsFailureReviewTest do
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Testing.Assertions.IgnoreFields
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Tests.TestsListTab

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_mock(tenant, name, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
          }
        },
        attrs
      ),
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

  describe "failures_count/1" do
    test "sums failing tests across nested groups" do
      failing = %{enabled: true, last_execution_result: :failure}
      erroring = %{enabled: true, last_execution_result: :error}
      passing = %{enabled: true, last_execution_result: :success}
      disabled = %{enabled: false, last_execution_result: :error}

      nodes = [
        {:test, failing, "a"},
        {:test, passing, "b"},
        {:group,
         %{
           children: [
             {:test, erroring, "c"},
             {:test, disabled, "d"},
             {:group, %{children: [{:test, failing, "e"}]}}
           ]
         }}
      ]

      assert TestsListTab.failures_count(nodes) == 3
    end

    test "a test whose result is not loaded never counts as failing" do
      assert TestsListTab.failures_count([{:test, %{enabled: true}, "a"}]) == 0
    end
  end

  describe "failure_review_resolved?/3" do
    setup do
      failed = fn id, actual ->
        %{
          "assertion_id" => id,
          "operator" => "equals",
          "passed" => false,
          "actual" => actual
        }
      end

      {:ok, execution: %{assertion_results: [failed.("a1", "new"), failed.("a2", "[REDACTED]")]}}
    end

    test "a redacted failure keeps the review open", %{execution: execution} do
      refute TestsListTab.failure_review_resolved?(execution, MapSet.new(["a1"]))

      refute TestsListTab.failure_review_resolved?(execution, MapSet.new(), %{
               "a1" => :passing,
               "a2" => :unknown
             })
    end

    test "a redacted failure is settled once resolved or passing", %{execution: execution} do
      assert TestsListTab.failure_review_resolved?(execution, MapSet.new(["a1", "a2"]))

      assert TestsListTab.failure_review_resolved?(execution, MapSet.new(["a1"]), %{
               "a2" => :passing
             })
    end

    test "what was accepted is not offered again beside a redacted failure",
         %{execution: execution} do
      assert [{"a1", {:value, "new"}}] =
               TestsListTab.open_assertions(execution, MapSet.new(), %{})

      assert TestsListTab.open_assertions(execution, MapSet.new(["a1"]), %{}) == []
      assert TestsListTab.open_assertions(execution, MapSet.new(), %{"a1" => :passing}) == []
    end
  end

  defp create_spy(tenant, name, expected) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: :spy,
        enabled: true,
        priority: 50,
        status_code: 200,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
        },
        assertions: %{
          "assertions" => [
            %{
              "id" => "assert-1",
              "type" => "response_body",
              "operator" => "equals",
              "value" => expected
            }
          ],
          "groups" => []
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_failed_assertion(tenant, test, expected, actual) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: :spy,
        execution_result: :failure,
        match_type: :conditions,
        assertion_results: %{
          "passed_count" => 0,
          "failed_count" => 1,
          "assertions" => [
            %{
              "assertion_id" => "assert-1",
              "assertion_type" => "response_body",
              "operator" => "equals",
              "passed" => false,
              "expected" => expected,
              "actual" => actual,
              "reason" => "Response body JSON does not match expected JSON"
            }
          ]
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # `request_header` is a type the modal cannot rebuild an exchange for, so
  # its state stays :unknown however the assertion is edited.
  defp create_request_header_spy(tenant, name, expected) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: :spy,
        enabled: true,
        priority: 10,
        status_code: 200,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
        },
        assertions: %{
          "assertions" => [
            %{
              "id" => "assert-header",
              "type" => "request_header",
              "header_name" => "x-trace",
              "operator" => "equals",
              "value" => expected
            }
          ],
          "groups" => []
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_failed_request_header_assertion(tenant, test, expected, actual) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: :spy,
        execution_result: :failure,
        match_type: :conditions,
        assertion_results: %{
          "passed_count" => 0,
          "failed_count" => 1,
          "assertions" => [
            %{
              "assertion_id" => "assert-header",
              "assertion_type" => "request_header",
              "operator" => "equals",
              "passed" => false,
              "expected" => expected,
              "actual" => actual
            }
          ]
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_presence_spy(tenant, name, operator) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: :spy,
        enabled: true,
        priority: 50,
        status_code: 200,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
        },
        assertions: %{
          "assertions" => [
            %{"id" => "assert-1", "type" => "request_body", "operator" => operator}
          ],
          "groups" => []
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_presence_failure(tenant, test, operator, actual) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: :spy,
        execution_result: :failure,
        match_type: :conditions,
        assertion_results: %{
          "passed_count" => 0,
          "failed_count" => 1,
          "assertions" => [
            %{
              "assertion_id" => "assert-1",
              "assertion_type" => "request_body",
              "operator" => operator,
              "passed" => false,
              "actual" => actual,
              "reason" => "Expected a request body, got none"
            }
          ]
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A mock parks its request assertions one level deeper than a spy does.
  defp create_mock_with_request_assertion(tenant, name, operator) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: ~s({"ok": true}),
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
        },
        assertions: %{
          "request" => %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{"id" => "assert-1", "type" => "request_body", "operator" => operator}
            ]
          }
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "accepting an emptiness assertion" do
    test "reaches a mock's request assertion under \"request\"", %{conn: conn, tenant: tenant} do
      mock =
        create_mock_with_request_assertion(tenant, "Mock With Request Assertion", "not_empty")

      record_presence_failure(tenant, mock, "not_empty", nil)

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("button[phx-click=review_failures]") |> render_click()
      html = view |> element("button[phx-click=accept_assertion_operator]") |> render_click()

      refute html =~ "Assertion not found in test"
      assert html =~ "passes now"

      reloaded =
        Ash.get!(Test, mock.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "is_empty"}] =
               get_in(reloaded.assertions, ["request", "assertions"])
    end

    test "flips not_empty to is_empty when no payload was sent", %{conn: conn, tenant: tenant} do
      spy = create_presence_spy(tenant, "Presence Spy", "not_empty")
      record_presence_failure(tenant, spy, "not_empty", nil)

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      # Nothing to copy, so the accept action is the opposite operator.
      assert html =~ "Expect no request body"
      refute html =~ "Update assertion to match actual"

      html = view |> element("button[phx-click=accept_assertion_operator]") |> render_click()

      # Re-run against the observed (absent) body: the condition holds now.
      assert html =~ "passes now"

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "is_empty"}] = reloaded.assertions["assertions"]
    end

    test "flips is_empty to not_empty when a payload was sent", %{conn: conn, tenant: tenant} do
      spy = create_presence_spy(tenant, "Payload Spy", "is_empty")
      record_presence_failure(tenant, spy, "is_empty", ~s({"a":1}))

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Expect a request body"

      view |> element("button[phx-click=accept_assertion_operator]") |> render_click()

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "not_empty"}] = reloaded.assertions["assertions"]
    end

    test "accept all settles an emptiness assertion too", %{conn: conn, tenant: tenant} do
      spy = create_presence_spy(tenant, "Bulk Presence Spy", "not_empty")
      record_presence_failure(tenant, spy, "not_empty", nil)

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("button[phx-click=review_failures]") |> render_click()
      html = view |> element("button[phx-click=accept_all_assertions]") |> render_click()

      assert html =~ "passes now"

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "is_empty"}] = reloaded.assertions["assertions"]
    end
  end

  describe "a failure reason stored as a map" do
    # `RequestBodyAssertion` reports a JSON diff as `%{reason:, expected:,
    # actual:}`, and rows written before the executor flattened it still carry
    # the MAP in `assertion_results`. Rendering a map in HEEx raises
    # `Protocol.UndefinedError`, so opening the review on one of those
    # executions used to 500 the whole Tests LiveView.
    test "the review modal renders it instead of raising", %{conn: conn, tenant: tenant} do
      spy = create_spy(tenant, "Map Reason Spy", "old-value")

      TestExecution
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: spy.id,
          execution_type: :spy,
          execution_result: :failure,
          match_type: :conditions,
          assertion_results: %{
            "passed_count" => 0,
            "failed_count" => 1,
            "assertions" => [
              %{
                "assertion_id" => "assert-1",
                "assertion_type" => "response_body",
                "operator" => "equals",
                "passed" => false,
                "expected" => "old-value",
                "actual" => "new-value",
                "reason" => %{
                  "reason" => "Response body JSON does not match expected JSON",
                  "expected" => "old-value",
                  "actual" => "new-value"
                }
              }
            ]
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Review Failure"
      assert html =~ "Response body JSON does not match expected JSON"
    end
  end

  describe "accepting values from the failure review" do
    test "accept all writes the observed values back to the test", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Assertion Spy", "old-value")
      record_failed_assertion(tenant, spy, "old-value", "new-value")

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Review Failure"
      assert html =~ "Accept all values"

      view |> element("button[phx-click=accept_all_assertions]") |> render_click()

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"id" => "assert-1", "value" => "new-value"}] =
               reloaded.assertions["assertions"]
    end

    test "a single accept marks the assertion and resolves the review", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Single Assertion Spy", "old-value")
      record_failed_assertion(tenant, spy, "old-value", "new-value")

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("button[phx-click=review_failures]") |> render_click()

      html = view |> element("button[phx-click=update_assertion]") |> render_click()

      # The modal stays put and reports that it is settled — resolving never
      # steps to the next item or closes the review on its own.
      assert html =~ "Nothing left to review"
      # Re-run against the observed value, so this is verified, not assumed.
      assert html =~ "passes now"
      refute html =~ "Update assertion to match actual"
    end

    test "a value redacted before it was stored is not accepted", %{conn: conn, tenant: tenant} do
      spy = create_spy(tenant, "Redacted Review Spy", "old-value")
      record_failed_assertion(tenant, spy, "old-value", ~s({"card": "[REDACTED]"}))

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Response body JSON does not match expected JSON"
      refute has_element?(view, "button[phx-click=update_assertion]")

      # A page rendered before the button was hidden can still send the event.
      view
      |> with_target("#tests-list-tab-mocks_spies")
      |> render_click("update_assertion", %{
        "assertion-id" => "assert-1",
        "actual" => "posted-value"
      })

      assert_push_event(view, "notification", %{
        type: "error",
        message:
          "The observed value was redacted before it was stored. Edit the assertion by hand."
      })

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"id" => "assert-1", "value" => "old-value"}] =
               reloaded.assertions["assertions"]
    end

    test "a failure still failing against the current config says so", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Stubborn Spy", "old-value")
      record_failed_assertion(tenant, spy, "old-value", "new-value")

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      # Re-run on open: the recorded value still does not satisfy the assertion.
      assert html =~ "still fails"
      refute html =~ "passes now"
    end

    test "normalization that fixes the condition is recognised without a rewrite", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Whitespace Spy", ~s({"a": 1}))
      record_failed_assertion(tenant, spy, ~s({"a": 1}), ~s({ "a":   1 }))

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "still fails"

      html = view |> element("button[phx-click=enable_normalize_json]") |> render_click()

      # The expected value was never touched — only the comparison rule was.
      assert html =~ "passes now"

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"value" => ~s({"a": 1})}] = reloaded.assertions["assertions"]
    end
  end

  describe "assertions nested in groups" do
    # The evaluator returns a TREE, and its passed/failed counts count nested
    # groups as units. A failure parked in a group used to be counted in the
    # header and rendered nowhere — invisible, and unreachable by every action
    # in the modal, since they all key off assertion_id.
    defp create_grouped_spy(tenant, name, expected) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: name,
          type: :spy,
          enabled: true,
          priority: 50,
          status_code: 200,
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
          },
          assertions: %{
            "assertions" => [],
            "groups" => [
              %{
                "assertions" => [
                  %{
                    "id" => "assert-grouped",
                    "type" => "response_body",
                    "operator" => "equals",
                    "value" => expected
                  }
                ],
                "groups" => []
              }
            ]
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp record_grouped_failure(tenant, test, expected, actual) do
      TestExecution
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          execution_type: :spy,
          execution_result: :failure,
          match_type: :conditions,
          assertion_results: %{
            "passed_count" => 1,
            "failed_count" => 1,
            "assertions" => [
              %{
                "assertion_id" => "assert-flat",
                "assertion_type" => "status_code",
                "passed" => true
              }
            ],
            "groups" => [
              %{
                "passed" => false,
                "passed_count" => 0,
                "failed_count" => 1,
                "assertions" => [
                  %{
                    "assertion_id" => "assert-grouped",
                    "assertion_type" => "response_body",
                    "operator" => "equals",
                    "passed" => false,
                    "expected" => expected,
                    "actual" => actual,
                    "reason" => "Response body JSON does not match expected JSON"
                  }
                ],
                "groups" => []
              }
            ]
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    test "a failure inside a group is rendered, not just counted", %{conn: conn, tenant: tenant} do
      spy = create_grouped_spy(tenant, "Grouped Spy", ~s({"a":1}))
      record_grouped_failure(tenant, spy, ~s({"a":1}), ~s({"a":2}))

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Review Failure"
      # The header counted it all along; the row is the part that was missing.
      assert html =~ "response_body"
      assert html =~ "Response body JSON does not match expected JSON"
    end

    test "a grouped failure stays actionable", %{conn: conn, tenant: tenant} do
      spy = create_grouped_spy(tenant, "Grouped Actionable Spy", ~s({"a":1}))
      record_grouped_failure(tenant, spy, ~s({"a":1}), ~s({"a":2}))

      {:ok, view, _html} = live(conn, "/tests")
      view |> element("button[phx-click=review_failures]") |> render_click()

      view |> element("button[phx-click=update_assertion]") |> render_click()

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      # The accepted body is stored as the STRING it arrived as. It used to be
      # stored decoded, and a map in `value` made every later evaluation raise
      # inside `Jason.decode/1` — the accept action broke the assertion it was
      # meant to repair.
      assert [%{"id" => "assert-grouped", "value" => ~s({"a":2})}] =
               reloaded.assertions["groups"] |> hd() |> Map.get("assertions")
    end
  end

  describe "ignoring fields from the failure review" do
    test "suggests exactly the paths that differ", %{conn: conn, tenant: tenant} do
      spy = create_spy(tenant, "Drifting Spy", ~s({"a":1,"trace":"x"}))
      record_failed_assertion(tenant, spy, ~s({"a":1,"trace":"x"}), ~s({"a":1,"trace":"y"}))

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Ignore fields"

      assert has_element?(
               view,
               ~s|button[phx-click=ignore_assertion_field][phx-value-path="$.trace"]|
             )

      # $.a matches on both sides, so it is not offered.
      refute has_element?(
               view,
               ~s|button[phx-click=ignore_assertion_field][phx-value-path="$.a"]|
             )
    end

    test "ignoring the drifting field settles the assertion without rewriting it", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Ignorable Spy", ~s({"a":1,"trace":"x"}))
      record_failed_assertion(tenant, spy, ~s({"a":1,"trace":"x"}), ~s({"a":1,"trace":"y"}))

      {:ok, view, _html} = live(conn, "/tests")
      html = view |> element("button[phx-click=review_failures]") |> render_click()
      assert html =~ "still fails"

      html =
        view
        |> element(~s|button[phx-click=ignore_assertion_field][phx-value-path="$.trace"]|)
        |> render_click()

      # Verified by re-running the assertion, not merely accepted.
      assert html =~ "passes now"

      # ...and the row stops presenting as an open failure. The stored
      # verdict stays "failed" forever, so styling on it alone left a
      # settled row wearing a red X under a "nothing left to review" banner.
      assert html =~ "Was failing:"
      refute html =~ "Reason:"

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      # The expected value is untouched — only what gets compared changed.
      assert [%{"value" => ~s({"a":1,"trace":"x"}), "ignore_fields" => "$.trace"}] =
               reloaded.assertions["assertions"]
    end

    test "an already-ignored path is not offered again while others still differ", %{
      conn: conn,
      tenant: tenant
    } do
      # Two drifting fields, so the assertion still fails after the first
      # ignore and the panel stays on screen to be inspected.
      expected = ~s({"a":1,"trace":"x","seq":"1"})
      actual = ~s({"a":1,"trace":"y","seq":"2"})

      spy = create_spy(tenant, "Repeat Spy", expected)
      record_failed_assertion(tenant, spy, expected, actual)

      {:ok, view, _html} = live(conn, "/tests")
      view |> element("button[phx-click=review_failures]") |> render_click()

      html =
        view
        |> element(~s|button[phx-click=ignore_assertion_field][phx-value-path="$.trace"]|)
        |> render_click()

      assert html =~ "still fails"
      assert html =~ "Ignored here"

      refute has_element?(
               view,
               ~s|button[phx-click=ignore_assertion_field][phx-value-path="$.trace"]|
             )

      # The one that still differs is still on offer.
      assert has_element?(
               view,
               ~s|button[phx-click=ignore_assertion_field][phx-value-path="$.seq"]|
             )
    end

    test "ignore all clears every suggested path at once", %{conn: conn, tenant: tenant} do
      expected = ~s({"a":1,"trace":"x","seq":"1"})
      actual = ~s({"a":1,"trace":"y","seq":"2"})

      spy = create_spy(tenant, "Bulk Spy", expected)
      record_failed_assertion(tenant, spy, expected, actual)

      {:ok, view, _html} = live(conn, "/tests")
      view |> element("button[phx-click=review_failures]") |> render_click()

      html =
        view
        |> element(~s|button[phx-click=ignore_assertion_field][phx-value-path="$.seq,$.trace"]|)
        |> render_click()

      assert html =~ "passes now"

      # ...and the row stops presenting as an open failure. The stored
      # verdict stays "failed" forever, so styling on it alone left a
      # settled row wearing a red X under a "nothing left to review" banner.
      assert html =~ "Was failing:"
      refute html =~ "Reason:"

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"ignore_fields" => "$.seq, $.trace"}] = reloaded.assertions["assertions"]
    end
  end

  describe "tenant-wide assertion ignore rules" do
    defp tenant_globals(tenant) do
      reloaded = Ash.get!(Tenant, tenant.id, actor: Alternera.SystemActor.new())
      IgnoreFields.paths(reloaded.assertion_ignored_field_patterns)
    end

    test "globally ignoring writes to the tenant, not the test", %{conn: conn, tenant: tenant} do
      spy = create_spy(tenant, "Global Spy", ~s({"a":1,"trace":"x"}))
      record_failed_assertion(tenant, spy, ~s({"a":1,"trace":"x"}), ~s({"a":1,"trace":"y"}))

      {:ok, view, _html} = live(conn, "/tests")
      view |> element("button[phx-click=review_failures]") |> render_click()

      view
      |> element(~s|button[phx-click=globally_ignore_assertion_field][phx-value-path="$.trace"]|)
      |> render_click()

      assert tenant_globals(tenant) == ["$.trace"]

      # The test itself is untouched — that is the whole point of "globally".
      reloaded_test =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      refute Map.has_key?(hd(reloaded_test.assertions["assertions"]), "ignore_fields")
    end

    test "a tenant-wide rule settles the assertion and stops being suggested", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Global Settle Spy", ~s({"a":1,"trace":"x"}))
      record_failed_assertion(tenant, spy, ~s({"a":1,"trace":"x"}), ~s({"a":1,"trace":"y"}))

      {:ok, view, _html} = live(conn, "/tests")
      html = view |> element("button[phx-click=review_failures]") |> render_click()
      assert html =~ "still fails"

      html =
        view
        |> element(
          ~s|button[phx-click=globally_ignore_assertion_field][phx-value-path="$.trace"]|
        )
        |> render_click()

      # Re-checked against the tenant rule, not merely assumed.
      assert html =~ "passes now"
      # The tenant rule settled it, so the row must stop reading as open.
      assert html =~ "Was failing:"
      refute html =~ "Reason:"
    end

    test "a tenant-wide rule clears the reviewed test's failing state", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_spy(tenant, "Stuck Spy", ~s({"a":1,"trace":"x"}))
      record_failed_assertion(tenant, spy, ~s({"a":1,"trace":"x"}), ~s({"a":1,"trace":"y"}))

      # `last_execution_result` only counts executions newer than the test's own
      # updated_at, so the test reads as failing until something saves it. The
      # per-assertion ignore writes to the test and clears this for free; a
      # tenant rule writes to the TENANT, and without an explicit touch the
      # settled assertion came back in the failure queue forever.
      assert failing_now?(spy) == true

      {:ok, view, _html} = live(conn, "/tests")
      view |> element("button[phx-click=review_failures]") |> render_click()

      view
      |> element(~s|button[phx-click=globally_ignore_assertion_field][phx-value-path="$.trace"]|)
      |> render_click()

      refute failing_now?(spy)
    end

    defp failing_now?(test) do
      reloaded =
        Test
        |> Ash.Query.filter(id == ^test.id)
        |> Ash.Query.load(:last_execution_result)
        |> Ash.read_one!(actor: Alternera.SystemActor.new(), tenant: test.tenant_id)

      TestsListTab.failing?(%{
        enabled: reloaded.enabled,
        last_execution_result: reloaded.last_execution_result
      })
    end

    test "an existing tenant rule is shown and not offered again", %{conn: conn, tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(
        :update_testing,
        %{
          assertion_ignored_field_patterns: [%{"path" => "$.trace", "reason" => "preexisting"}]
        },
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

      # Two drifting fields so the assertion still fails and the panel stays up.
      expected = ~s({"a":1,"trace":"x","seq":"1"})
      actual = ~s({"a":1,"trace":"y","seq":"2"})

      spy = create_spy(tenant, "Preexisting Global Spy", expected)
      record_failed_assertion(tenant, spy, expected, actual)

      {:ok, view, _html} = live(conn, "/tests")
      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "Ignored tenant-wide"
      refute has_element?(view, ~s|button[phx-value-path="$.trace"]|)

      assert has_element?(
               view,
               ~s|button[phx-click=ignore_assertion_field][phx-value-path="$.seq"]|
             )
    end
  end

  describe "failure review queue" do
    test "settling one item steps to the next, the last one ends the review", %{
      conn: conn,
      tenant: tenant
    } do
      first = create_spy(tenant, "Aardvark Spy", "old-value")
      second = create_spy(tenant, "Bison Spy", "old-value")

      record_failed_assertion(tenant, first, "old-value", "new-value")
      record_failed_assertion(tenant, second, "old-value", "new-value")

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "1 of 2"
      assert html =~ first.name

      html = view |> element("button[phx-click=accept_all_assertions]") |> render_click()

      # Settled, so the review moves on to the one still outstanding.
      assert html =~ "2 of 2"
      assert html =~ second.name

      html = view |> element("button[phx-click=accept_all_assertions]") |> render_click()

      # Nothing outstanding left: the modal says so instead of vanishing.
      assert html =~ "All failures handled"
      refute html =~ "Assertion Results"
    end

    test "an accepted assertion that cannot be re-checked stays accepted", %{
      conn: conn,
      tenant: tenant
    } do
      first = create_request_header_spy(tenant, "Aardvark Header Spy", "old-value")
      second = create_spy(tenant, "Bison Spy", "old-value")

      record_failed_request_header_assertion(tenant, first, "old-value", "new-value")
      record_failed_assertion(tenant, second, "old-value", "new-value")

      {:ok, view, _html} = live(conn, "/tests")

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "1 of 2"
      # Nothing to re-run it against — say so rather than leaving a live
      # failure looking settled.
      assert html =~ "not re-checked"

      html = view |> element("button[phx-click=update_assertion]") |> render_click()

      assert html =~ "2 of 2"

      html = view |> element("button[phx-click=failure_previous]") |> render_click()

      # Back on the first item: accepting it was the only thing that could
      # settle it, so it must not read as outstanding again.
      assert html =~ "1 of 2"
      assert html =~ "accepted"
      refute html =~ "not re-checked"
    end

    test "steps through every failing mock and ends the queue", %{conn: conn, tenant: tenant} do
      first = create_mock(tenant, "Alpha Failing Mock", %{priority: 10})
      second = create_mock(tenant, "Beta Failing Mock", %{priority: 20})
      passing = create_mock(tenant, "Gamma Passing Mock", %{priority: 30})

      record_execution(tenant, first, :error)
      record_execution(tenant, second, :failure)
      record_execution(tenant, passing, :success)

      {:ok, view, _html} = live(conn, "/tests")
      # The list is read on the socket after the first render.
      html = render(view)

      assert html =~ "Review 2 failures"

      html = view |> element("button[phx-click=review_failures]") |> render_click()

      assert html =~ "1 of 2"
      assert html =~ first.name

      html = view |> element("button[phx-click=failure_next]") |> render_click()

      assert html =~ "2 of 2"
      assert html =~ second.name

      # Past the last one the modal closes rather than looping.
      view |> element("button[phx-click=failure_next]") |> render_click()

      refute has_element?(view, "button[phx-click=failure_next]")
    end

    test "the count bubbles up the label tree", %{conn: conn, tenant: tenant} do
      failing_one = create_mock(tenant, "Tree Failing One", %{labels: %{"env" => "prod"}})
      failing_two = create_mock(tenant, "Tree Failing Two", %{labels: %{"env" => "prod"}})
      healthy = create_mock(tenant, "Tree Healthy", %{labels: %{"env" => "prod"}})

      record_execution(tenant, failing_one, :error)
      record_execution(tenant, failing_two, :failure)
      record_execution(tenant, healthy, :success)

      {:ok, view, _html} = live(conn, "/tests")

      assert has_element?(view, "[title='2 mock(s) in this group are failing']")
      assert has_element?(view, "button[phx-click=node_review_failures]")

      html = view |> element("button[phx-click=node_review_failures]") |> render_click()

      assert html =~ "1 of 2"
      # Same identifier as the update review: name, labels, organize-by path.
      assert html =~ "env:"
      assert html =~ "prod"
    end

    test "Show only narrows the tree to the failing, and back", %{conn: conn, tenant: tenant} do
      failing = create_mock(tenant, "Broken", %{labels: %{"env" => "prod"}})
      healthy = create_mock(tenant, "Healthy", %{labels: %{"env" => "prod"}})
      record_execution(tenant, failing, :failure)
      record_execution(tenant, healthy, :success)

      {:ok, view, _html} = live(conn, "/tests?tests_group_by=env")
      refute has_element?(view, "#test-tree-toggle-#{failing.id}")

      view |> element("#tests-attention-failing") |> render_click()
      assert has_element?(view, "#test-tree-toggle-#{failing.id}")
      refute has_element?(view, "#test-tree-toggle-#{healthy.id}")

      # What was open before is open again: nothing.
      view |> element("#tests-attention-all") |> render_click()
      refute has_element?(view, "#test-tree-toggle-#{failing.id}")
      refute has_element?(view, "#tests-attention-all")
    end

    test "an action on a narrowed group reaches only what is shown", %{
      conn: conn,
      tenant: tenant
    } do
      failing = create_mock(tenant, "Broken", %{labels: %{"env" => "prod"}})
      healthy = create_mock(tenant, "Healthy", %{labels: %{"env" => "prod"}})
      record_execution(tenant, failing, :failure)

      {:ok, view, _html} = live(conn, "/tests?tests_group_by=env")
      view |> element("#tests-attention-failing") |> render_click()
      view |> element("[phx-click=node_delete_tests]", "Delete all 1 tests") |> render_click()

      # The delete runs in a task of its own; the node is busy until the page
      # hears that it is over, so nothing more can go after that.
      assert_eventually(fn ->
        refute has_element?(view, "[phx-click=node_delete_tests][disabled]")
        {:ok, left} = Ash.read(Test, authorize?: false, tenant: tenant.id)
        assert Enum.map(left, & &1.id) == [healthy.id]
      end)
    end

    test "the table is narrowed too after Show only", %{conn: conn, tenant: tenant} do
      failing = create_mock(tenant, "Broken", %{labels: %{"env" => "prod"}})
      create_mock(tenant, "Healthy", %{labels: %{"env" => "prod"}})
      record_execution(tenant, failing, :failure)

      {:ok, view, _html} = live(conn, "/tests?tests_group_by=env")
      view |> element("#tests-attention-failing") |> render_click()
      assert render(view) =~ "Showing 1 of 2 tests"

      view |> element("button[phx-click=switch_view][phx-value-mode=table]") |> render_click()
      assert render(view) =~ "Showing 1 of 1 tests"
      view |> element("#tests-attention-all") |> render_click()
      assert render(view) =~ "Showing 2 of 2 tests"
    end

    test "another grouping while narrowed opens its own groups, Show all closes them", %{
      conn: conn,
      tenant: tenant
    } do
      failing = create_mock(tenant, "Broken", %{labels: %{"env" => "prod", "team" => "b"}})
      other = create_mock(tenant, "Healthy", %{labels: %{"env" => "prod", "team" => "a"}})
      record_execution(tenant, failing, :failure)

      {:ok, view, _html} = live(conn, "/tests?tests_group_by=env")
      # Open before narrowing: "0" is then `env: prod`, by team `team: a`.
      view |> element("#tree-group-toggle-0") |> render_click()
      view |> element("#tests-attention-failing") |> render_click()

      list = with_target(view, "#tests-list-tab-mocks_spies")
      render_click(list, "add_group_key", %{"key" => "team"})
      render_click(list, "remove_group_key", %{"key" => "env"})
      assert has_element?(view, "#test-tree-toggle-#{failing.id}")

      view |> element("#tests-attention-all") |> render_click()
      refute has_element?(view, "#test-tree-toggle-#{other.id}")
      refute has_element?(view, "#test-tree-toggle-#{failing.id}")
    end

    test "a test that stops failing leaves the narrowed tree, the last one ends it", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_mock(tenant, "Broken A", %{labels: %{"env" => "prod"}})
      b = create_mock(tenant, "Broken B", %{labels: %{"env" => "prod"}})
      for mock <- [a, b], do: record_execution(tenant, mock, :failure)

      {:ok, view, _html} = live(conn, "/tests?tests_group_by=env")
      view |> element("#tests-attention-failing") |> render_click()

      # A disabled mock is not failing.
      view |> element("#test-tree-toggle-#{a.id}") |> render_click()
      refute has_element?(view, "#test-tree-toggle-#{a.id}")
      assert has_element?(view, "#test-tree-toggle-#{b.id}")

      # With none left the tree is whole, its groups as they were: closed.
      view |> element("#test-tree-toggle-#{b.id}") |> render_click()
      refute has_element?(view, "#tests-attention")
      refute has_element?(view, "#test-tree-toggle-#{b.id}")
      view |> element("#tree-group-toggle-0") |> render_click()
      assert has_element?(view, "#test-tree-toggle-#{a.id}")
    end

    test "Show all loads a row it opens again", %{conn: conn, tenant: tenant} do
      failing = create_mock(tenant, "Broken")
      record_execution(tenant, failing, :failure)

      {:ok, view, _html} = live(conn, "/tests?tests_group_by=host")
      view |> element("#tree-group-toggle-0") |> render_click()

      row = "[phx-click=toggle_tree_expand][phx-value-test-id='#{failing.id}']"

      unless has_element?(view, "#test-day-#{failing.id}"),
        do: view |> element(row) |> render_click()

      assert has_element?(view, "#test-day-#{failing.id}")
      refute has_element?(view, "#test-day-#{failing.id}", "Loading…")

      view |> element("#tests-attention-failing") |> render_click()
      view |> element(row) |> render_click()
      refute has_element?(view, "#test-day-#{failing.id}")

      view |> element("#tests-attention-all") |> render_click()
      assert has_element?(view, "#test-day-#{failing.id}")
      refute has_element?(view, "#test-day-#{failing.id}", "Loading…")
    end

    test "no button when nothing is failing", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, "Healthy Mock")
      record_execution(tenant, mock, :success)

      {:ok, _view, html} = live(conn, "/tests")

      refute html =~ "Review 1 failure"
    end
  end
end
