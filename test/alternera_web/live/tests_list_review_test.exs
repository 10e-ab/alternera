defmodule AlterneraWeb.TestsListReviewTest do
  @moduledoc """
  The Tests list's review of update candidates: the review queue and the
  diff modal's per-section accept. Split from `AlterneraWeb.TestsListTabTest`
  so that ExUnit runs the parts side by side; the setup and helpers are
  `AlterneraWeb.TestsListTabHelpers`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraWeb.TestsListTabHelpers

  alias Alternera.Testing.Test
  alias Alternera.Testing.TestUpdateCandidate

  setup :setup_tests_list_tab

  describe "review queue" do
    defp candidate_for(tenant, test_record, body_diff) do
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"content_type" => "json"},
          response_diff: body_diff,
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    test "the toolbar counts mocks with updates under the current filter", %{
      conn: conn,
      tenant: tenant
    } do
      for _ <- 1..2 do
        t = create_test_record(tenant, %{update_available: true})
        candidate_for(tenant, t, "- a\n+ b")
      end

      create_test_record(tenant, %{update_available: false})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      # The list is read on the socket after the first render.
      html = render(view)

      assert html =~ "Review 2 updates"
    end

    # The review steps through every pending candidate, so the button counts
    # those, not the mocks that hold them.
    test "the toolbar counts each pending update of a mock", %{conn: conn, tenant: tenant} do
      t = create_test_record(tenant, %{update_available: true})
      for diff <- ["- a\n+ b", "- c\n+ d", "- e\n+ f"], do: candidate_for(tenant, t, diff)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      assert render(view) =~ "Review 3 updates"

      # The three share one diff, so the panel folds them into one entry
      # and says how many it stands for.
      expand_test_row(view, t.id)

      assert view
             |> element("#test-attention-#{t.id}")
             |> render()
             |> then(&Regex.scan(~r/phx-click="view_diff"/, &1))
             |> length() == 1

      assert has_element?(
               view,
               "#test-attention-#{t.id} [id^='test-attention-alike-']",
               "3 alike"
             )
    end

    test "the tree's group badge counts each pending update", %{conn: conn, tenant: tenant} do
      t = create_test_record(tenant, %{update_available: true, labels: %{"app" => "parts"}})
      for diff <- ["- a\n+ b", "- c\n+ d"], do: candidate_for(tenant, t, diff)

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=app")

      assert render(view) =~ "2 update(s) to review in this group"
    end

    # Dismiss is the one verdict that auto-advances: it means "not this one",
    # so a queued review moves straight on. Other resolutions (apply, rule)
    # still stay on the resolved candidate until the user presses Next.
    test "dismissing in a queued review advances to the next candidate", %{
      conn: conn,
      tenant: tenant
    } do
      first = create_test_record(tenant, %{name: "AAA first", update_available: true})
      second = create_test_record(tenant, %{name: "ZZZ second", update_available: true})
      candidate_for(tenant, first, "- a\n+ b")
      candidate_for(tenant, second, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      html = render(view)
      assert html =~ "1 of 2"
      assert html =~ "Review Changes"

      # Dismissing lands on the second candidate; the first keeps its slot.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ second.name
      refute html =~ "this update was dismissed"
      refute has_element?(view, ~s(button[phx-click="review_previous"][disabled]))

      # Dismissing the last one ends the review.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "All updates handled"
    end

    # Deliberate behavior change: a rule that settles the open candidate no
    # longer auto-advances the queue — it stays on screen in its resolved
    # state until the user presses Next.
    test "resolving a queued candidate via a rule stays on it until Next", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      assert render(view) =~ "1 of 2"

      # An ignore-all-body rule settles this candidate outright — the view
      # stays on its resolved state, and the item keeps its slot.
      view
      |> element(
        ~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="all"][phx-value-test-id="#{a.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "1 of 2 · 1 left"
      assert html =~ "Nothing left to review"

      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "2 of 2 · 1 left"
    end

    # Next is disabled while the LAST pending candidate is on screen; once
    # everything BEHIND is still pending, resolving the last one keeps Next
    # disabled too — the "All updates handled" panel may only appear when
    # nothing remains anywhere.
    test "Next dead-ends while anything is still pending, and only then ends the review", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "ZZZ second", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      refute has_element?(view, ~s(button[phx-click="review_next"][disabled]))

      # Skip to the last pending item: nothing ahead, so Next greys out.
      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "2 of 2"
      assert has_element?(view, ~s(button[phx-click="review_next"][disabled]))

      # Dismissing tries to advance, finds nothing ahead and stays on the
      # dismissed state. The first candidate is still pending (behind us),
      # so Next must NOT lead to the "all handled" panel.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ "this update was dismissed"
      refute html =~ "All updates handled"
      assert has_element?(view, ~s(button[phx-click="review_next"][disabled]))

      # The disabled attribute is only a client-side hint — pushing the event
      # straight to the component must be a no-op too.
      view
      |> with_target("#tests-list-tab-mocks_spies")
      |> render_click("review_next", %{})

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ "this update was dismissed"

      # Previous is the way back to the one still pending.
      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      html = render(view)
      assert html =~ "1 of 2 · 1 left"
      assert html =~ a.name

      # Dismissing the last unsettled candidate leaves nothing to settle, so
      # the review ends right there.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "All updates handled"
    end

    test "Next stops on items settled elsewhere and shows them settled", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "MMM second", update_available: true})
      c = create_test_record(tenant, %{name: "ZZZ third", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      cand_b = candidate_for(tenant, b, "- c\n+ d")
      cand_c = candidate_for(tenant, c, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      assert render(view) =~ "1 of 3"

      # Everything after the open candidate gets resolved elsewhere.
      for cand <- [cand_b, cand_c] do
        {:ok, _} =
          TestUpdateCandidate.dismiss_update(cand, %{dismissed_reason: "elsewhere"},
            authorize?: false,
            tenant: tenant.id
          )
      end

      # Next stops on each settled item in its own slot; each one counts as
      # settled once the walk has seen it.
      view |> element(~s(button[phx-click="review_next"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 3 · 2 left"
      assert html =~ b.name
      assert html =~ "this update was dismissed"

      view |> element(~s(button[phx-click="review_next"])) |> render_click()

      html = render(view)
      assert html =~ "3 of 3 · 1 left"
      assert html =~ c.name

      # Back to the one still pending; dismissing it leaves nothing to
      # settle, so the review ends.
      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      assert render(view) =~ a.name
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "All updates handled"
    end

    test "a review where every candidate resolves on open never opens the modal", %{
      conn: conn,
      tenant: tenant
    } do
      covered_attrs = %{
        update_available: true,
        ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}
      }

      covered1 = create_test_record(tenant, covered_attrs)
      covered2 = create_test_record(tenant, covered_attrs)
      cand1 = candidate_for(tenant, covered1, "- a\n+ b")
      cand2 = candidate_for(tenant, covered2, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      assert render(view) =~ "Review 2 updates"

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      # Nothing was left to show: no review position, no diff, no end panel.
      html = render(view)
      refute has_element?(view, "#diff-review-modal", "1 of 2")
      refute has_element?(view, "#diff-review-modal", "2 of 2")
      refute html =~ "remaining"
      refute html =~ "All updates handled"

      # The walk still resolved both candidates and refreshed the toolbar.
      for cand <- [cand1, cand2] do
        reloaded = Ash.get!(TestUpdateCandidate, cand.id, authorize?: false, tenant: tenant.id)
        assert reloaded.dismissed_reason == "Covered by ignore rules"
      end

      refute render(view) =~ "Review 2 updates"
    end

    test "Next leaves the candidate pending", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate = candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      view |> element(~s(button[phx-click="review_next"])) |> render_click()

      assert render(view) =~ "2 of 2"

      reloaded =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert is_nil(reloaded.applied_at)
      assert is_nil(reloaded.dismissed_at)
    end

    test "Previous steps back, and is disabled on the first item", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      assert render(view) =~ ~s(phx-click="review_previous")
      assert has_element?(view, ~s(button[phx-click="review_previous"][disabled]))

      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "2 of 2"
      refute has_element?(view, ~s(button[phx-click="review_previous"][disabled]))

      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      assert render(view) =~ "1 of 2"
    end

    # A settled candidate keeps its slot: Previous leads back to it, shown
    # settled, so a position means the same item to everyone in the review.
    test "Previous leads back to a settled candidate", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      # Dismissing #1 moves straight on to #2.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "2 of 2 · 1 left"

      view |> element(~s(button[phx-click="review_previous"])) |> render_click()

      html = render(view)
      assert html =~ "1 of 2 · 1 left"
      assert html =~ "this update was dismissed"
      refute has_element?(view, ~s(button[phx-click="dismiss_update"]))
    end

    test "the review scope is the loaded page, not the whole filter", %{
      conn: conn,
      tenant: tenant
    } do
      # 25 mocks with updates: more than one page of 20.
      for i <- 1..25 do
        t = create_test_record(tenant, %{name: "Mock #{100 + i}", update_available: true})
        candidate_for(tenant, t, "- a\n+ b")
      end

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      # The list is read on the socket after the first render.
      html = render(view)

      assert html =~ "Review 20 updates"
      refute html =~ "Review 25 updates"
    end

    test "Previous over a removed candidate steps further back, not fatal", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "MMM second", update_available: true})
      c = create_test_record(tenant, %{name: "ZZZ third", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      gone = candidate_for(tenant, b, "- c\n+ d")
      candidate_for(tenant, c, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "3 of 3"

      # The one we would step back onto disappears from under us.
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      view |> element(~s(button[phx-click="review_previous"])) |> render_click()

      # The vanished entry is pruned as Previous walks past it.
      html = render(view)
      assert html =~ "1 of 2"
      assert html =~ a.name
    end

    test "a candidate removed mid-queue is skipped, not fatal", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "MMM second", update_available: true})
      c = create_test_record(tenant, %{name: "ZZZ third", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      gone = candidate_for(tenant, b, "- c\n+ d")
      candidate_for(tenant, c, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      assert render(view) =~ "1 of 3"

      # Something else destroys the queued candidate while the review is open.
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      # Dismissing advances, prunes the vanished entry on the way past and
      # lands on the last real one.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ c.name
    end

    test "closing part-way through a queue refreshes every row it touched", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "ZZZ second", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      assert render(view) =~ "Review 2 updates"

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      # Dismiss the first (which lands on the second), then abandon the queue.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "2 of 2 · 1 left"

      view
      |> element(~s{button[phx-click="close_diff_modal"]:not([id$="-close-x"])})
      |> render_click()

      # The first test's row must not be left advertising an update it no longer has.
      html = render(view)
      assert html =~ "Review 1 update"
      refute html =~ "Review 2 updates"
    end

    test "resolving a single review updates the toolbar count", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate = candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      assert render(view) =~ "Review 2 updates"

      expand_test_row(view, a.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{a.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      assert render(view) =~ "Review 1 update"
    end

    test "dismissing in a single-candidate review keeps the modal open on the dismissed state",
         %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      candidate = candidate_for(tenant, a, "- a\n+ b")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, a.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{a.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "Review Changes"
      assert html =~ "this update was dismissed"
      assert html =~ "User dismissed"
      # Single-item reviews get neither the nav header nor the end panel.
      refute html =~ "All updates handled"
      refute html =~ "remaining"
      refute has_element?(view, ~s(button[phx-click="review_next"]))

      reloaded = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
      assert reloaded.dismissed_at != nil
    end

    test "candidates already covered by rules are pruned as the review starts", %{
      conn: conn,
      tenant: tenant
    } do
      covered =
        create_test_record(tenant, %{
          name: "AAA covered",
          update_available: true,
          ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}
        })

      real1 = create_test_record(tenant, %{name: "MMM real one", update_available: true})
      real2 = create_test_record(tenant, %{name: "ZZZ real two", update_available: true})
      covered_candidate = candidate_for(tenant, covered, "- a\n+ b")
      candidate_for(tenant, real1, "- c\n+ d")
      candidate_for(tenant, real2, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      # The covered one never costs a step OR a queue slot — the review
      # starts on the first real one and counts only the two real ones.
      html = render(view)
      assert html =~ "1 of 2"
      assert html =~ real1.name

      resolved =
        Ash.get!(TestUpdateCandidate, covered_candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert resolved.dismissed_reason == "Covered by ignore rules"
    end
  end

  describe "per-section accept in diff modal" do
    setup %{tenant: tenant} do
      exchange =
        Alternera.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://api.example.com/thing",
          status_code: 201,
          request_headers: %{"host" => "api.example.com"},
          response_headers: %{"content-type" => "application/json", "x-new" => "yes"},
          response_text_body: ~s({"name":"Bob"}),
          response_content_type: "application/json",
          response_time_us: 1000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # The exchange came back 201 where the mock records 200. Body and headers
      # are only comparable once the operator has declared the two statuses the
      # same outcome, so these per-section tests start from that answer already
      # given - the un-answered case is covered by its own test below.
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          ignored_diff_patterns: %{"status_code" => %{"allowed_status_codes" => [200, 201]}}
        })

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
            response_diff: "- {\"name\":\"Alice\"}\n+ {\"name\":\"Bob\"}",
            headers_diff: %{"x-new" => %{"change" => "added", "value" => "yes"}},
            status_code_changed: true,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      %{test_record: test_record, candidate: candidate}
    end

    test "accepting the body keeps the modal open and leaves headers and status pending", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      view = open_diff_modal(conn, test_record, candidate)

      view
      |> element(~s(button[phx-click="apply_body_only"]))
      |> render_click()

      html = render(view)

      # Modal is still open with the untouched sections showing.
      assert html =~ "Review Changes"
      assert html =~ "Headers Changed"
      assert html =~ "Status Code Differs"
      # The body was taken, so it no longer reports a change.
      refute html =~ "Body Changed"

      # Body written; status and headers deliberately untouched.
      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"name":"Bob"})
      assert reloaded.status_code == 200
      refute Map.has_key?(reloaded.response_headers, "x-new")

      # And the candidate is NOT closed out while sections remain.
      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert is_nil(candidate.applied_at)
      assert is_nil(candidate.dismissed_at)
    end

    test "the candidate is applied once every section has been accepted", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      view = open_diff_modal(conn, test_record, candidate)

      view |> element(~s(button[phx-click="apply_body_only"])) |> render_click()
      view |> element(~s(button[phx-click="apply_status_code"])) |> render_click()
      view |> element(~s(button[phx-click="apply_headers_only"])) |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"name":"Bob"})
      assert reloaded.status_code == 201
      assert reloaded.response_headers["x-new"] == "yes"

      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert candidate.applied_at != nil
      assert is_nil(candidate.dismissed_at)

      assert render(view) =~ "Nothing left to review"
    end

    test "an unanswered status difference shows the finding alone, with no accept-all", %{
      conn: conn,
      tenant: tenant,
      candidate: candidate
    } do
      # Same fixture without the operator's answer: the statuses are still an
      # open question, so nothing below them has been compared.
      plain =
        create_test_record(tenant, %{
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"}
        })

      moved =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: plain.id,
            exchange_id: candidate.exchange_id,
            similarity_score: 0.95,
            diff_summary: %{
              "comparison" => "status_only",
              "recorded_status" => 200,
              "observed" => %{"200" => 46, "201" => 14},
              "examined" => 60,
              "window_hours" => 24
            },
            response_diff: nil,
            headers_diff: %{},
            status_code_changed: true,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, plain, moved)
      html = render(view)

      assert html =~ "Status Code Differs"
      assert html =~ "14 of 60 matching exchanges returned 201"
      assert html =~ "Body and headers are not compared while the statuses differ"

      # Nothing was compared below the status, so nothing below it is offered.
      refute html =~ "Body Changed"
      refute html =~ "Headers Changed"

      # And the button that copies the whole exchange onto the mock is gone -
      # it would write back exactly the body the modal refused to look at.
      refute html =~ ~s(phx-click="apply_update")

      # The two answers are both on offer.
      assert html =~ ~s(phx-click="apply_status_code")
      assert html =~ ~s(phx-click="allow_status_codes")
    end

    test "allowing both statuses records the rule and reopens comparison", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      plain =
        create_test_record(tenant, %{
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"}
        })

      moved =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: plain.id,
            exchange_id: candidate.exchange_id,
            similarity_score: 0.95,
            diff_summary: %{"comparison" => "status_only"},
            headers_diff: %{},
            status_code_changed: true,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, plain, moved)

      view |> element(~s(button[phx-click="allow_status_codes"])) |> render_click()

      reloaded = Ash.get!(Test, plain.id, authorize?: false, tenant: tenant.id)

      assert get_in(reloaded.ignored_diff_patterns, ["status_code", "allowed_status_codes"]) ==
               [200, 201]

      # The mock still serves what it records - allowing is a comparison
      # decision, not a response change.
      assert reloaded.status_code == 200

      # With the question answered, the body is compared again.
      html = render(view)
      assert html =~ "Body Changed"
      refute html =~ "Body and headers are not compared while the statuses differ"

      # Unused in this test but kept explicit: the shared fixture is untouched.
      assert test_record.status_code == 200
    end

    test "a candidate resolved only by ignore rules is dismissed with a reason", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      view = open_diff_modal(conn, test_record, candidate)

      # Ignore all three dimensions via the in-modal rule controls.
      view
      |> element(~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="all"]))
      |> render_click()

      view |> element(~s(button[phx-click="ignore_header_diff"])) |> render_click()
      view |> element(~s(button[phx-click="ignore_status_code_diff"])) |> render_click()

      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert is_nil(candidate.applied_at), "nothing was written to the mock"
      assert candidate.dismissed_at != nil
      assert candidate.dismissed_reason == "Covered by ignore rules"

      # The mock itself is untouched.
      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"name":"Alice"})
      assert reloaded.status_code == 200
    end
  end
end
