defmodule ReactiveProxyWeb.TestsFailureReviewTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxyWeb.Tests.TestsListTab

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
              "actual" => actual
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
        Ash.get!(Test, mock.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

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
        Ash.get!(Test, spy.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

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
        Ash.get!(Test, spy.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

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
        Ash.get!(Test, spy.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

      assert [%{"operator" => "is_empty"}] = reloaded.assertions["assertions"]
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
        Ash.get!(Test, spy.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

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
        Ash.get!(Test, spy.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

      assert [%{"value" => ~s({"a": 1})}] = reloaded.assertions["assertions"]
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

      {:ok, view, html} = live(conn, "/tests")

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

    test "no button when nothing is failing", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, "Healthy Mock")
      record_execution(tenant, mock, :success)

      {:ok, _view, html} = live(conn, "/tests")

      refute html =~ "Review 1 failure"
    end
  end
end
