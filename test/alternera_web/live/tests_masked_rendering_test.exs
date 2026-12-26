defmodule AlterneraWeb.TestsMaskedRenderingTest do
  @moduledoc """
  The read-only renderings of a test's stored values on the tests pages: a
  row's match conditions, a version's changes, an execution's results and
  snapshots, the update review.

  A viewer who may not see the tenant's recorded values
  (`Alternera.MaskingAccess`) is sent the mask token in their place. The
  actions behind those renderings still work on what is stored: restoring a
  version writes the values the version holds, and accepting an observed
  value writes what was observed.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.SettingsCache
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Components.TestExecutionComponents
  alias AlterneraWeb.Tests.TestsListTab

  @mask Alternera.Settings.default_mask_value()

  @header "X-Customer-Ref"
  @header_value "cust-SEKRIT-header"
  @condition_value "cond-SEKRIT-header"
  @expected_value "want-SEKRIT-header"
  @observed_value "seen-SEKRIT-header"
  @card "4111-5555-6666"
  @body ~s({"card": "#{@card}", "note": "lunch"})
  @assertion_id "a1b2c3d4-0000-4000-8000-000000000001"

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_headers: [String.downcase(@header)],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    editor = MaskingFixtures.member(tenant, "developer")

    spy =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Masked spy #{System.unique_integer([:positive])}",
        type: :spy,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_headers: %{@header => @header_value, "Content-Type" => "application/json"},
        response_text_body: @body,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{
            "type" => "header",
            "field" => @header,
            "operator" => "equals",
            "value" => @condition_value
          }
        },
        assertions: %{
          "request" => %{
            "assertions" => [
              %{
                "id" => @assertion_id,
                "type" => "request_header",
                "operator" => "equals",
                "header_name" => @header,
                "value" => @expected_value,
                "enabled" => true
              }
            ]
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: conn, tenant: tenant, admin: admin, editor: editor, spy: spy}
  end

  defp refute_stored_values(html) do
    refute html =~ @header_value
    refute html =~ @condition_value
    refute html =~ @expected_value
    refute html =~ @observed_value
    refute html =~ @card
  end

  defp stored(test, tenant), do: Ash.get!(Test, test.id, authorize?: false, tenant: tenant.id)

  defp assert_row_rendered(view, id, tries \\ 100) do
    cond do
      render(view) =~ ~s(data-row-id="#{id}") ->
        :ok

      tries > 0 ->
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)

      true ->
        flunk("row #{id} never rendered")
    end
  end

  defp expand_row(view, id) do
    assert_row_rendered(view, id)
    view |> element(~s([data-row-id="#{id}"] div.main-row-content)) |> render_click()
    render(view)
  end

  defp failed_execution(ctx, observed \\ @observed_value, expected \\ @expected_value) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        test_id: ctx.spy.id,
        execution_type: :spy,
        execution_result: :failure,
        match_type: :conditions,
        failure_reason: "Header '#{@header}' has value '#{observed}' but expected '#{expected}'",
        request_snapshot: %{
          "method" => "GET",
          "host" => "masked.example.test",
          "path" => "/pay?token=tok-SEKRIT-param",
          "headers" => %{@header => observed, "accept" => "application/json"},
          "body_preview" => @body
        },
        response_snapshot: %{
          "status_code" => 200,
          "headers" => %{@header => @header_value, "content-type" => "application/json"},
          "body" => @body
        },
        assertion_results: %{
          "passed_count" => 0,
          "failed_count" => 1,
          "assertions" => [
            %{
              "assertion_id" => @assertion_id,
              "assertion_type" => "request_header",
              "operator" => "equals",
              "passed" => false,
              "expected" => expected,
              "actual" => observed,
              "reason" =>
                "Header '#{@header}' has value '#{observed}' " <>
                  "but expected '#{expected}'"
            }
          ]
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  describe "the tests list" do
    test "shows a developer the match conditions masked", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.editor), "/tests?tests_view=table")

      html = expand_row(view, ctx.spy.id)

      assert html =~ "test-details-matches-#{ctx.spy.id}"
      assert html =~ @header
      assert html =~ @mask
      refute_stored_values(html)
    end

    test "shows a tenant admin what is stored", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/tests?tests_view=table")

      assert expand_row(view, ctx.spy.id) =~ @condition_value
    end

    test "masks the conditions of a test in the labels tree", ctx do
      html =
        render_component(&TestsListTab.test_details/1,
          test: ctx.spy,
          myself: nil,
          buttons: false,
          masking_scope: TestDisplayMasking.scope(ctx.editor, ctx.tenant.id)
        )

      assert html =~ @mask
      refute_stored_values(html)

      shown =
        render_component(&TestsListTab.test_details/1,
          test: ctx.spy,
          myself: nil,
          buttons: false,
          masking_scope: TestDisplayMasking.scope(ctx.admin, ctx.tenant.id)
        )

      assert shown =~ @condition_value
    end
  end

  describe "the compiled source" do
    test "is not offered to a developer, and refused when asked for", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.editor), "/tests?tests_view=table")

      refute has_element?(view, "#download-source-mock")

      render_click(view, "download_source", %{"version" => "1", "type" => "mock"})

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "not allowed to see"
      refute_push_event(view, "download", %{}, 50)
    end
  end

  describe "execution details" do
    test "are masked for a developer in the execution modal", ctx do
      execution = failed_execution(ctx)

      {:ok, view, html} =
        live(
          log_in_user(ctx.conn, ctx.editor),
          "/tests?tests_view=table&execution_id=#{execution.id}"
        )

      for page <- [html, render(view)] do
        refute_stored_values(page)
        refute page =~ "tok-SEKRIT-param"
      end

      page = render(view)
      assert page =~ "request_header"
      assert page =~ @mask
      # The unmasked parts of the recorded body are still there.
      assert page =~ "lunch"
    end

    test "are masked for a developer in the editor's Response", ctx do
      failed_execution(ctx)

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.editor),
          "/tests/#{ctx.spy.id}/edit?test_layout=form"
        )

      view |> element("#test-tab-executions") |> render_click()
      html = render(view)

      assert html =~ "Header &#39;#{@header}&#39; has value"
      refute_stored_values(html)
    end

    test "are masked for a developer in the notice of a request test's run", ctx do
      execution = failed_execution(ctx)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.editor), "/tests?tests_view=table")

      send(view.pid, {:probe_complete, ctx.spy.id, execution})

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "Header '#{@header}' has value '#{@mask}'"
      refute_stored_values(message)
    end

    test "accept what was observed, not the mask the page was sent", ctx do
      execution = failed_execution(ctx)

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.editor),
          "/tests?tests_view=table&execution_id=#{execution.id}"
        )

      view
      |> with_target("#tests-list-tab-mocks_spies")
      |> render_click("update_assertion", %{"assertion-id" => @assertion_id, "actual" => @mask})

      refute_stored_values(render(view))

      [assertion] = get_in(stored(ctx.spy, ctx.tenant).assertions, ["request", "assertions"])
      assert assertion["value"] == @observed_value
    end

    test "are masked for a developer in the executions tab", ctx do
      execution = failed_execution(ctx)

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.editor), "/tests?tests_tab=executions")

      html = expand_row(view, execution.id)

      assert html =~ "Assertion Results"
      assert html =~ @mask
      refute_stored_values(html)
      refute html =~ "tok-SEKRIT-param"
    end

    test "show a tenant admin what was recorded", ctx do
      execution = failed_execution(ctx)

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/tests?tests_tab=executions")

      html = expand_row(view, execution.id)

      assert html =~ @observed_value
      assert html =~ @expected_value
    end

    test "do not accept a value redacted before it was stored", ctx do
      execution = failed_execution(ctx, "[REDACTED]")

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/tests?tests_tab=executions")

      assert expand_row(view, execution.id) =~ "Assertion Results"
      refute has_element?(view, ~s(button[phx-click="update_assertion"]))

      # A page rendered before the button was hidden can still send the event.
      view
      |> with_target("[data-phx-component]:has(#test-executions-table)")
      |> render_click("update_assertion", %{
        "assertion-id" => @assertion_id,
        "execution-id" => execution.id,
        "actual" => "posted-value"
      })

      assert_push_event(view, "notification", %{
        type: "error",
        message:
          "The observed value was redacted before it was stored. Edit the assertion by hand."
      })

      [assertion] = get_in(stored(ctx.spy, ctx.tenant).assertions, ["request", "assertions"])
      assert assertion["value"] == @expected_value
    end

    # Both sides are masked for a developer, so nothing differs on the page and
    # only the record tells that the value was redacted.
    test "say in the executions tab that the compared values were redacted", ctx do
      execution = failed_execution(ctx, "[REDACTED]")

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.editor), "/tests?tests_tab=executions")

      html = expand_row(view, execution.id)

      assert html =~ "The compared values were redacted before they were stored."
      refute html =~ "Content is identical"
      refute has_element?(view, ~s(button[phx-click="enable_normalize_json"]))
      refute has_element?(view, ~s(button[phx-click="update_assertion"]))
    end

    test "say in the execution modal that the compared values were redacted", ctx do
      execution = failed_execution(ctx, "[REDACTED]")

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.editor),
          "/tests?tests_view=table&execution_id=#{execution.id}"
        )

      html = render(view)

      assert html =~ "The compared values were redacted before they were stored."
      refute html =~ "Content is identical"
      refute has_element?(view, ~s(button[phx-click="enable_normalize_json"]))
      refute has_element?(view, ~s(button[phx-click="update_assertion"]))
    end
  end

  # Two different values are drawn as the same token, so the page's diff is
  # empty although whitespace had nothing to do with the failure.
  describe "a failure whose two values are drawn alike" do
    @masked_note "The compared values look the same once they are masked for you."
    @normalize ~s(button[phx-click="enable_normalize_json"])

    test "is said to differ in what is masked, in the executions tab", ctx do
      execution = failed_execution(ctx)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.editor), "/tests?tests_tab=executions")

      html = expand_row(view, execution.id)

      assert html =~ @masked_note
      refute html =~ "Content is identical"
      refute has_element?(view, @normalize)
      refute_stored_values(html)
    end

    test "is said to differ in what is masked, in the execution modal", ctx do
      execution = failed_execution(ctx)

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.editor),
          "/tests?tests_view=table&execution_id=#{execution.id}"
        )

      html = render(view)

      assert html =~ @masked_note
      refute html =~ "Content is identical"
      refute has_element?(view, @normalize)
      refute_stored_values(html)
    end

    test "is called identical for an admin when only whitespace differs", ctx do
      execution = failed_execution(ctx, ~s({"a": 1}), ~s({"a":1}))
      conn = log_in_user(ctx.conn, ctx.admin)

      {:ok, tab, _html} = live(conn, "/tests?tests_tab=executions")
      expand_row(tab, execution.id)

      {:ok, modal, _html} = live(conn, "/tests?tests_view=table&execution_id=#{execution.id}")

      for view <- [tab, modal] do
        html = render(view)
        assert html =~ "Content is identical"
        refute html =~ @masked_note
        assert has_element?(view, @normalize)
      end
    end

    test "is told from the stored result, or else from the mask token" do
      stored = %{"assertion_id" => @assertion_id, "expected" => "a", "actual" => "b"}
      execution = %{assertion_results: %{"assertions" => [stored]}}
      hidden = %{stored | "expected" => @mask, "actual" => @mask}

      masked? = fn execution, item ->
        TestExecutionComponents.redacted_values(execution, item).masked
      end

      assert masked?.(execution, hidden)
      assert masked?.(execution, %{stored | "actual" => ~s({"card": "#{@mask}"})})
      refute masked?.(execution, stored)

      # A stored value that is the token itself was not masked for the viewer.
      refute masked?.(%{assertion_results: %{"assertions" => [hidden]}}, hidden)

      without_results = %{assertion_results: nil}
      assert masked?.(without_results, hidden)
      assert masked?.(without_results, %{expected: "a", actual: @mask})
      refute masked?.(without_results, stored)
    end
  end

  describe "version history" do
    setup ctx do
      # A second version, so the first can be restored over it.
      ctx.spy
      |> Ash.Changeset.for_update(:update, %{
        response_headers: %{@header => "cust-later-value"},
        response_text_body: ~s({"note": "later"})
      })
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      :ok
    end

    defp open_history(conn, user, test) do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tests/#{test.id}/history")
      view
    end

    # One version is open at a time: each is opened in turn, and the page as
    # it was with that version open is returned beside its id.
    defp expand_versions(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(button[phx-click="toggle_expand"]))
      |> LazyHTML.attribute("phx-value-version-id")
      |> Enum.map(&{&1, expand_version(view, &1)})
    end

    defp expand_version(view, version_id) do
      if has_element?(view, "#version-#{version_id}-changes") do
        render(view)
      else
        view
        |> element(~s(button[phx-click="toggle_expand"][phx-value-version-id="#{version_id}"]))
        |> render_click()
      end
    end

    test "shows a developer a version's values masked", ctx do
      view = open_history(ctx.conn, ctx.editor, ctx.spy)

      versions = expand_versions(view)
      assert length(versions) == 2

      for {_version_id, html} <- versions do
        refute_stored_values(html)
      end

      assert Enum.any?(versions, fn {_id, html} -> html =~ @mask end)
    end

    test "compares two versions masked", ctx do
      view = open_history(ctx.conn, ctx.editor, ctx.spy)

      for {version_id, _html} <- expand_versions(view) do
        view
        |> element(
          ~s(input[phx-click="toggle_version_select"][phx-value-version-id="#{version_id}"])
        )
        |> render_click()
      end

      html = view |> element(~s(button[phx-click="compare_versions"])) |> render_click()

      assert html =~ "Version Comparison"
      refute_stored_values(html)
    end

    test "restores the values a version holds, not their masked rendering", ctx do
      view = open_history(ctx.conn, ctx.editor, ctx.spy)

      # Newest first: the last one is the version the test was created as.
      {create_version, html} = view |> expand_versions() |> List.last()
      assert html =~ "Restore this version"
      assert html =~ @mask

      assert stored(ctx.spy, ctx.tenant).response_headers[@header] == "cust-later-value"
      expand_version(view, create_version)

      html =
        view
        |> element(
          ~s(button[phx-click="restore_version"][phx-value-version-id="#{create_version}"])
        )
        |> render_click()

      refute_stored_values(html)

      restored = stored(ctx.spy, ctx.tenant)
      assert restored.response_headers[@header] == @header_value
      assert restored.response_text_body == @body
      assert get_in(restored.conditions, ["1", "value"]) == @condition_value
    end

    test "shows a tenant admin what a version holds", ctx do
      view = open_history(ctx.conn, ctx.admin, ctx.spy)

      assert Enum.any?(expand_versions(view), fn {_id, html} -> html =~ @header_value end)
    end
  end
end
