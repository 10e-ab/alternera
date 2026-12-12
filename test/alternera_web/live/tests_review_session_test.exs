defmodule AlterneraWeb.TestsReviewSessionTest do
  @moduledoc """
  The update review as a shared review (spec 060): two people's pages in
  one tenant see each other in the review, Next and Previous pass over the
  item the other is on, a dismiss by one reaches the other's open modal and
  queue, an agent's proposal can be taken or declined, and without the
  `:collaborative_editing` gate the second person reviews alone.

  Ada and Bob are tenant admins; the agent is Ada's API key.
  """

  # Each test's review and editing sessions are keyed by its own tenant and
  # stopped when it exits, and the licence override follows `$callers`, so
  # the application's registry and supervisor are shared safely.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.MaskingFixtures
  alias Alternera.Review.Session
  alias Alternera.Review.Sessions
  alias Alternera.Testing.Review
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestUpdateCandidate

  setup do
    tenant = create_tenant(%{name: "Review together #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    bob = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Bob"})

    on_exit(fn ->
      if pid = Sessions.lookup(tenant.id),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok,
     tenant: tenant,
     ada_user: ada,
     ada: log_in_user(build_conn(), ada),
     bob: log_in_user(build_conn(), bob)}
  end

  defp mock(tenant, name) do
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
        update_available: true,
        response_text_body: ~s({"ok": true}),
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Oldest first, as the review queue orders them.
  defp candidates(tenant, names) do
    names
    |> Enum.with_index()
    |> Enum.map(fn {name, index} ->
      test = mock(tenant, name)

      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"content_type" => "json"},
          response_diff: "- a#{index}\n+ b#{index}",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.add(DateTime.utc_now(), index - 100, :second)
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end)
  end

  defp open_review(conn) do
    {:ok, view, _html} = live(conn, "/tests?tests_view=table")
    view |> element(~s(button[phx-click="review_updates"])) |> render_click()
    view
  end

  # A session message reaches TestsLive, which hands it to the list tab with
  # `send_update` — a second message to itself. Two round trips see both.
  defp settle(view) do
    render(view)
    render(view)
  end

  defp gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  defp agent(user) do
    %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{
            id: "key-review-agent",
            role: :tenant_admin,
            name: "review-agent"
          })
    }
  end

  defp stored(tenant, candidate),
    do: Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)

  # Both clicks at the same moment, made a real race: the session is held
  # until both views are blocked on it (their joins), so each view's join
  # sees the other with no item yet. Picking from that snapshot let both
  # land on the first item; the pick has to be the session's own.
  defp click_both_at_once(tenant, views, selector) do
    {:ok, session} = Sessions.open(tenant.id)
    :ok = :sys.suspend(session)

    tasks =
      Enum.map(views, fn view ->
        Task.async(fn -> view |> element(selector) |> render_click() end)
      end)

    wait_until(fn -> Process.info(session, :message_queue_len) == {:message_queue_len, 2} end)
    :ok = :sys.resume(session)
    Enum.each(tasks, &Task.await/1)
    session
  end

  defp wait_until(check, tries \\ 200) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("the views never reached the review session")

      true ->
        Process.sleep(5)
        wait_until(check, tries - 1)
    end
  end

  defp people_foci(session) do
    session |> Session.snapshot() |> Map.fetch!(:participants) |> Enum.map(& &1.focus)
  end

  test "two people in the update review see each other", ctx do
    candidates(ctx.tenant, ["AAA one", "BBB two"])

    ada = open_review(ctx.ada)
    bob = open_review(ctx.bob)
    settle(ada)

    refute has_element?(ada, "#diff-review-presence-participants", "Ada")
    assert has_element?(ada, "#diff-review-presence-participants", "Bob")
    assert has_element?(bob, "#diff-review-presence-participants", "Ada")
    refute has_element?(bob, "#diff-review-presence-participants", "Bob")
  end

  # Review sessions are `:temporary` (`Editing.SessionSupervisor`): the
  # pages hear of the crash (`Editing.SessionWatch`), join a fresh session
  # and claim their items again, so they still see each other.
  test "a review session that crashes is joined again by both pages", ctx do
    candidates(ctx.tenant, ["AAA one", "BBB two"])

    ada = open_review(ctx.ada)
    bob = open_review(ctx.bob)
    settle(ada)
    old = Sessions.lookup(ctx.tenant.id)

    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}

    assert_eventually(fn ->
      settle(ada)
      settle(bob)
      fresh = Sessions.lookup(ctx.tenant.id)
      assert is_pid(fresh) and fresh != old
      assert fresh |> people_foci() |> Enum.reject(&is_nil/1) |> length() == 2
    end)

    settle(ada)
    assert has_element?(ada, "#diff-review-presence-participants", "Bob")
    assert has_element?(bob, "#diff-review-presence-participants", "Ada")
  end

  test "each chip says where that person is, and a click opens their item", ctx do
    candidates(ctx.tenant, ["AAA one", "BBB two"])

    ada = open_review(ctx.ada)
    bob = open_review(ctx.bob)
    settle(ada)

    # Ada is on 1, Bob passed over it to 2.
    assert has_element?(ada, "#diff-review-presence-participants [data-editing-place]", "· 2")
    assert has_element?(bob, "#diff-review-presence-participants [data-editing-place]", "· 1")

    ada
    |> element("#diff-review-presence-participants button[phx-click='review_jump']")
    |> render_click()

    html = render(ada)
    assert html =~ "2 of 2"
    assert html =~ "BBB two"
    assert has_element?(ada, "#diff-review-presence-on-item", "Bob is on this")

    settle(bob)
    assert has_element?(bob, "#diff-review-presence-participants [data-editing-place]", "· here")
  end

  test "the item open in the review goes into the assistant's page context", ctx do
    [one, _two] = candidates(ctx.tenant, ["AAA one", "BBB two"])

    ada = open_review(ctx.ada)
    render(ada)

    assert AlterneraWeb.TestsLive.assistant_page_context(assigns(ada))[:review_item] ==
             "candidate:#{one.id}"

    ada
    |> element(~s{button[phx-click="close_diff_modal"]:not([id$="-close-x"])})
    |> render_click()

    render(ada)
    assert AlterneraWeb.TestsLive.assistant_page_context(assigns(ada))[:review_item] == nil
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  test "a decision on a test the table does not show adds no row", ctx do
    shown = mock(ctx.tenant, "AAA shown")
    hidden = mock(ctx.tenant, "ZZZ hidden")

    {:ok, view, _html} = live(ctx.bob, "/tests?tests_view=table&tests_name=AAA")
    assert has_element?(view, "[id^=tests-list-]", "AAA shown")

    for test <- [hidden, shown] do
      Review.notify(ctx.tenant.id, %{
        test_id: test.id,
        item: "failure:#{test.id}",
        verdict: :accepted_assertions,
        by: "Ada",
        at: DateTime.utc_now()
      })
    end

    settle(view)
    assert has_element?(view, "[id^=tests-list-]", "AAA shown")
    refute render(view) =~ "ZZZ hidden"
  end

  test "two people opening the update review at once land on different items", ctx do
    [one, two] = candidates(ctx.tenant, ["AAA one", "BBB two"])

    {:ok, ada, _html} = live(ctx.ada, "/tests?tests_view=table")
    {:ok, bob, _html} = live(ctx.bob, "/tests?tests_view=table")

    session =
      click_both_at_once(ctx.tenant, [ada, bob], ~s(button[phx-click="review_updates"]))

    items = ["candidate:#{one.id}", "candidate:#{two.id}"]
    assert Enum.sort(people_foci(session)) == Enum.sort(items)

    shown =
      for view <- [ada, bob],
          item <- items,
          has_element?(view, "[data-review-item='#{item}']"),
          do: item

    assert Enum.sort(shown) == Enum.sort(items)
  end

  test "Next passes over the item somebody else is on", ctx do
    [_one, _two, three] = candidates(ctx.tenant, ["AAA one", "BBB two", "CCC three"])

    ada = open_review(ctx.ada)
    ada |> element(~s(button[phx-click="review_next"])) |> render_click()
    assert render(ada) =~ "2 of 3"

    # Ada is on the second now; Bob starts on the first, which nobody holds.
    bob = open_review(ctx.bob)
    assert render(bob) =~ "1 of 3"
    assert render(bob) =~ "AAA one"

    bob |> element(~s(button[phx-click="review_next"])) |> render_click()
    html = render(bob)
    assert html =~ "3 of 3"
    assert html =~ "CCC three"
    assert has_element?(bob, "[data-review-item='candidate:#{three.id}']")
  end

  test "a dismiss by somebody else reaches the open modal and the queue", ctx do
    [one, _two] = candidates(ctx.tenant, ["AAA one", "BBB two"])

    ada = open_review(ctx.ada)

    # Bob passes over the one Ada is on, then steps back to it: only claimed
    # items are left behind him, so Previous opens the nearest of them.
    bob = open_review(ctx.bob)
    assert render(bob) =~ "BBB two"
    bob |> element(~s(button[phx-click="review_previous"])) |> render_click()
    assert render(bob) =~ "AAA one"
    assert has_element?(bob, "#diff-review-presence-on-item", "Ada is on this")

    ada |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
    assert stored(ctx.tenant, one).dismissed_at

    settle(bob)
    html = render(bob)
    assert has_element?(bob, "#diff-review-presence-outside", "Dismissed by Ada")
    assert html =~ "this update was dismissed by Ada"
    assert html =~ "1 of 2 · 1 left"

    # Ada's own dismiss never shows her a banner.
    settle(ada)
    refute has_element?(ada, "#diff-review-presence-outside")
  end

  test "one person in two tabs: a dismiss in one reaches the modal in the other", ctx do
    [one, _two] = candidates(ctx.tenant, ["AAA one", "BBB two"])

    first = open_review(ctx.ada)
    second = open_review(log_in_user(build_conn(), ctx.ada_user))
    assert render(second) =~ "BBB two"
    second |> element(~s(button[phx-click="review_previous"])) |> render_click()
    assert render(second) =~ "AAA one"

    first |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
    assert stored(ctx.tenant, one).dismissed_at

    # The verdict is told by the tab it came from, not by the name on it.
    settle(second)
    html = render(second)
    assert has_element?(second, "#diff-review-presence-outside", "Dismissed by Ada")
    assert html =~ "1 of 2 · 1 left"

    settle(first)
    refute has_element?(first, "#diff-review-presence-outside")
  end

  test "an agent's proposal is taken with one click", ctx do
    [one, _two] = candidates(ctx.tenant, ["AAA one", "BBB two"])
    ada = open_review(ctx.ada)

    session = Sessions.lookup(ctx.tenant.id)
    {:ok, agent_id, _snapshot} = Session.join(session, agent(ctx.ada_user), lease: true)

    {:ok, _proposal} =
      Session.propose(
        session,
        agent_id,
        "candidate:#{one.id}",
        "dismiss",
        "only a request id changed"
      )

    settle(ada)
    assert has_element?(ada, "#diff-review-presence-proposal", "review-agent")
    assert has_element?(ada, "#diff-review-presence-proposal", "Dismiss")
    assert has_element?(ada, "#diff-review-presence-proposal", "only a request id changed")

    ada |> element("#diff-review-presence-take") |> render_click()

    assert stored(ctx.tenant, one).dismissed_at
    # Dismiss moves a queued review on, as the modal's own button does.
    assert render(ada) =~ "BBB two"
  end

  test "a taken mark-as-applied proposal settles the update as applied", ctx do
    [one, _two] = candidates(ctx.tenant, ["AAA one", "BBB two"])
    ada = open_review(ctx.ada)

    session = Sessions.lookup(ctx.tenant.id)
    {:ok, agent_id, _snapshot} = Session.join(session, agent(ctx.ada_user), lease: true)

    {:ok, _} =
      Session.propose(session, agent_id, "candidate:#{one.id}", "mark_applied", "body taken")

    settle(ada)
    assert has_element?(ada, "#diff-review-presence-proposal", "Mark as applied")

    ada |> element("#diff-review-presence-take") |> render_click()

    stored = stored(ctx.tenant, one)
    assert stored.applied_at
    refute stored.dismissed_at
    assert render(ada) =~ "1 of 2 · 1 left"
  end

  test "taking a proposal on an update someone already settled says so", ctx do
    [one] = candidates(ctx.tenant, ["AAA one"])
    ada = open_review(ctx.ada)

    session = Sessions.lookup(ctx.tenant.id)
    {:ok, agent_id, _snapshot} = Session.join(session, agent(ctx.ada_user), lease: true)

    {:ok, _} =
      Session.propose(session, agent_id, "candidate:#{one.id}", "mark_applied", "body taken")

    settle(ada)

    # Settled behind the page's back: no decision reaches the view.
    one
    |> Ash.Changeset.for_update(:dismiss_update, %{dismissed_reason: "User dismissed"})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    ada |> element("#diff-review-presence-take") |> render_click()

    stored = stored(ctx.tenant, one)
    assert stored.dismissed_at
    refute stored.applied_at

    assert_push_event(ada, "notification", %{
      type: "error",
      message: "This update was already handled by someone else"
    })
  end

  test "Decline withdraws the proposal", ctx do
    [one] = candidates(ctx.tenant, ["AAA one"])
    ada = open_review(ctx.ada)

    session = Sessions.lookup(ctx.tenant.id)
    {:ok, agent_id, _snapshot} = Session.join(session, agent(ctx.ada_user), lease: true)
    {:ok, _} = Session.propose(session, agent_id, "candidate:#{one.id}", "dismiss", "volatile")

    settle(ada)
    assert has_element?(ada, "#diff-review-presence-proposal")

    ada |> element("#diff-review-presence-decline") |> render_click()
    settle(ada)

    refute has_element?(ada, "#diff-review-presence-proposal")
    assert Session.snapshot(session).proposals == %{}
    assert is_nil(stored(ctx.tenant, one).dismissed_at)
  end

  test "Take is not offered for a verdict the modal does not offer", ctx do
    [one] = candidates(ctx.tenant, ["AAA one"])
    ada = open_review(ctx.ada)

    session = Sessions.lookup(ctx.tenant.id)
    {:ok, agent_id, _snapshot} = Session.join(session, agent(ctx.ada_user), lease: true)
    {:ok, _} = Session.propose(session, agent_id, "candidate:#{one.id}", "accept_status", "201")

    settle(ada)

    assert has_element?(
             ada,
             "#diff-review-presence-proposal-blocked",
             "status code has not changed"
           )

    refute has_element?(ada, "#diff-review-presence-take")
  end

  test "without the collaborative editing gate the second person reviews alone", ctx do
    gate(false)
    [one, _two] = candidates(ctx.tenant, ["AAA one", "BBB two"])

    ada = open_review(ctx.ada)
    bob = open_review(ctx.bob)

    assert has_element?(
             bob,
             "#diff-review-presence-solo",
             "Ada is already reviewing. Reviewing together needs the collaborative editing licence; you are reviewing on your own."
           )

    refute has_element?(bob, "#diff-review-presence-participants")

    # Bob is not in the session, so nothing tells his queue about Ada: he
    # starts on the first item and his own verdicts still work.
    assert render(bob) =~ "AAA one"
    bob |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
    assert stored(ctx.tenant, one).dismissed_at
    assert render(bob) =~ "BBB two"

    settle(ada)
    refute has_element?(ada, "#diff-review-presence-participants", "Bob")
  end

  describe "the failure review" do
    defp failing_spy(tenant, name) do
      spy =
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
            conditions: %{"0" => %{"type" => "method", "value" => "GET"}},
            assertions: %{
              "assertions" => [
                %{
                  "id" => "assert-1",
                  "type" => "response_body",
                  "operator" => "equals",
                  "value" => ~s({"v":1})
                }
              ],
              "groups" => []
            }
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      Alternera.Testing.TestExecution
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
                "expected" => ~s({"v":1}),
                "actual" => ~s({"v":2}),
                "reason" => "Response body JSON does not match expected JSON"
              }
            ]
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      spy
    end

    defp open_failures(conn) do
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      view |> element("button[phx-click=review_failures]") |> render_click()
      view
    end

    test "two people opening the failure review at once land on different failures", ctx do
      first = failing_spy(ctx.tenant, "AAA failing")
      second = failing_spy(ctx.tenant, "BBB failing")

      {:ok, ada, _html} = live(ctx.ada, "/tests?tests_view=table")
      {:ok, bob, _html} = live(ctx.bob, "/tests?tests_view=table")

      session =
        click_both_at_once(ctx.tenant, [ada, bob], "button[phx-click=review_failures]")

      items = ["failure:#{first.id}", "failure:#{second.id}"]
      assert Enum.sort(people_foci(session)) == Enum.sort(items)

      shown =
        for view <- [ada, bob],
            item <- items,
            has_element?(view, "[data-review-item='#{item}']"),
            do: item

      assert Enum.sort(shown) == Enum.sort(items)
    end

    test "both see each other, the second starts on a failure nobody holds, and a proposal is taken",
         ctx do
      first = failing_spy(ctx.tenant, "AAA failing")
      second = failing_spy(ctx.tenant, "BBB failing")

      ada = open_failures(ctx.ada)
      shown_first = has_element?(ada, "[data-review-item='failure:#{first.id}']")
      ada_test = if shown_first, do: first, else: second
      bob_test = if shown_first, do: second, else: first

      bob = open_failures(ctx.bob)
      assert has_element?(bob, "[data-review-item='failure:#{bob_test.id}']")
      settle(ada)
      assert has_element?(ada, "#failure-review-presence-participants", "Bob")
      assert has_element?(bob, "#failure-review-presence-participants", "Ada")

      session = Sessions.lookup(ctx.tenant.id)
      {:ok, agent_id, _snapshot} = Session.join(session, agent(ctx.ada_user), lease: true)

      {:ok, _} =
        Session.propose(
          session,
          agent_id,
          "failure:#{ada_test.id}",
          "accept_assertions",
          "the value moved on purpose"
        )

      settle(ada)

      assert has_element?(
               ada,
               "#failure-review-presence-proposal",
               "Accept all failing assertions"
             )

      ada |> element("#failure-review-presence-take") |> render_click()

      stored = Ash.get!(Test, ada_test.id, authorize?: false, tenant: ctx.tenant.id)
      [assertion] = stored.assertions["assertions"]
      assert assertion["value"] in [~s({"v":2}), %{"v" => 2}]

      # Ada's accept is on another failure than Bob's: his modal says nothing.
      settle(bob)
      refute has_element?(bob, "#failure-review-presence-outside")
    end
  end
end
