defmodule AlterneraWeb.RequestLive.SendBackTest do
  @moduledoc """
  A built request that does not work, on its page: the box in the Next step
  card, the same text taken to the Conversation's editor, what the builder
  sees, the stages as blocks and the step in the top bar.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    asker = member(tenant, "log_viewer")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(tenant.id, asker, type.id, "Orders to the ERP", %{})
    {:ok, request} = Submissions.submit(request, asker, %{})

    for to <- [:approved, :in_progress, :built] do
      {:ok, now} = Submissions.get(tenant.id, admin, request.id)
      {:ok, _} = Submissions.transition(now, admin, to)
    end

    {:ok, view, _html} = live(log_in_user(conn, asker), "/requests/#{request.id}?tab=request")
    %{tenant: tenant, admin: admin, asker: asker, request: request, view: view}
  end

  defp messages(ctx) do
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    messages
  end

  test "the requester, who may not read accounts, is told who builds it", ctx do
    {:ok, now} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, _} = Submissions.assign(now, ctx.admin, ctx.admin.id)

    {:ok, seen} = Submissions.get(ctx.tenant.id, ctx.asker, ctx.request.id)
    assert seen.assignee.id == ctx.admin.id
    assert Submissions.user_name(seen.assignee) == Submissions.user_name(ctx.admin)
    refute seen.assignee.email

    {:ok, [listed]} = Submissions.list(ctx.tenant.id, ctx.asker)
    assert listed.assignee.id == ctx.admin.id
  end

  test "the stages are blocks, and the bar has both answers", %{view: view} do
    assert has_element?(view, "#request-stages li[data-stage=done]", "Built")

    assert has_element?(
             view,
             "#request-stages li[data-stage=current][aria-current=step]",
             "Confirm"
           )

    assert has_element?(view, "#page-bar #request-bar-next #request-bar-confirm")
    view |> element("#request-bar-not-working") |> render_click()
    assert_push_event(view, "request:scroll_to", %{id: "request-next-step"})
    assert has_element?(view, "#request-next-step #request-send-back")
    refute has_element?(view, "#request-bar-next")
  end

  test "it is sent back from the card, and the builder reads why", %{view: view} = ctx do
    view |> element("#request-not-working") |> render_click()
    refute has_element?(view, "#request-confirm")

    view |> form("#request-send-back", %{text: " "}) |> render_submit()
    assert has_element?(view, "#request-send-back-error", "Write something first")

    view |> element("#request-send-back-close") |> render_click()
    assert has_element?(view, "#request-confirm")

    view |> element("#request-not-working") |> render_click()
    view |> form("#request-send-back", %{text: "The **discount** is gone"}) |> render_submit()
    refute has_element?(view, "#request-send-back")
    assert has_element?(view, "#request-stages li[data-stage=current]", "Back from")
    assert [%{kind: :not_working}] = messages(ctx)

    {:ok, builder, _html} =
      live(log_in_user(build_conn(), ctx.admin), "/requests/#{ctx.request.id}?tab=request")

    assert has_element?(builder, "#request-sent-back q", "The discount is gone")
    builder |> element("#request-sent-back-open") |> render_click()
    [message] = messages(ctx)
    assert has_element?(builder, "#message-#{message.id} .alternera-pill", "Doesn't work")
    assert_push_event(builder, "request:scroll_to", %{id: "message-" <> _})
  end

  test "once it is confirmed nothing offers to send it back", %{view: view} = ctx do
    view |> element("#request-not-working") |> render_click()
    {:ok, now} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, _} = Submissions.confirm(now, ctx.admin)
    send(view.pid, :refresh)
    refute has_element?(view, "#request-send-back")

    view |> element("#request-tabs-conversation") |> render_click()
    assert has_element?(view, "#request-messages-kind-note")
    refute has_element?(view, "#request-messages-kind-not_working")
  end

  test "what was being written in the Conversation is kept", %{view: view} do
    view |> element("#request-tabs-conversation") |> render_click()

    view
    |> form("#request-messages-form", %{message: %{body: "A note, half"}})
    |> render_change()

    view |> element("#request-not-working") |> render_click()
    view |> form("#request-send-back", %{text: "Line 10"}) |> render_submit(%{to: "conversation"})

    both = "A note, half\n\nLine 10"
    assert_push_event(view, "prose-reset", %{value: ^both})
    view |> element("#request-messages-leave-send-back") |> render_click()
    assert_push_event(view, "prose-reset", %{value: "A note, half"})
  end

  test "someone who builds reads who sent it back", ctx do
    developer = member(ctx.tenant, "developer")
    {:ok, now} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, _, _} = Threads.send_back(now, ctx.admin, "Not yet")

    {:ok, view, _html} =
      live(log_in_user(build_conn(), developer), "/requests/#{ctx.request.id}?tab=request")

    assert has_element?(view, "#request-sent-back", Submissions.user_name(ctx.admin))
  end

  test "the list of requests says what is left of it", ctx do
    row = fn user ->
      {:ok, view, _html} = live(log_in_user(build_conn(), user), "/work?whose=everyone&state=all")
      render(view)
    end

    assert row.(ctx.asker) =~ "Try it and say whether it works"
    assert row.(ctx.admin) =~ "says whether it works"
    {:ok, now} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, _, _} = Threads.send_back(now, ctx.asker, "Not yet")
    assert row.(ctx.admin) =~ "Version 1 doesn&#39;t work: fix it"
  end

  test "what was typed goes along to the Conversation, and is sent there", %{view: view} = ctx do
    view |> element("#request-not-working") |> render_click()

    view
    |> form("#request-send-back", %{text: "Line 10 is wrong"})
    |> render_submit(%{to: "conversation"})

    assert_patch(view)
    assert has_element?(view, "#request-messages-kind-not_working[aria-checked=true]")

    assert_push_event(view, "prose-reset", %{
      id: "request-messages-body",
      value: "Line 10 is wrong",
      focus: true
    })

    # Cancel goes back to the section it came from.
    view |> element("#request-messages-leave-send-back") |> render_click()
    assert_patch(view)
    assert has_element?(view, "#request-tabs-request[aria-current=page]")
    assert messages(ctx) == []

    view |> element("#request-tabs-conversation") |> render_click()
    assert has_element?(view, "#request-messages-kind-note[aria-checked=true]")
    view |> element("#request-messages-kind-not_working") |> render_click()
    view |> form("#request-messages-form", %{message: %{body: ""}}) |> render_submit()
    assert has_element?(view, "#request-messages-add-error", "Write something first")
    view |> form("#request-messages-form", %{message: %{body: "Still wrong"}}) |> render_submit()

    assert [%{kind: :not_working, body: "Still wrong"}] = messages(ctx)
    refute has_element?(view, "#request-messages-kind-not_working")

    assert {:ok, %{status: :in_progress}} =
             Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
  end
end
