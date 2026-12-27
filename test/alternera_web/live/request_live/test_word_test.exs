defmodule AlterneraWeb.RequestLive.TestWordTest do
  @moduledoc """
  A person's word on a request's tests, on its page: who gets the buttons
  and what the others read, what a test does in words, a test changed
  since, one button for one's own request, and the builder's word in the
  requester's place with its question.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Specs.Library
  alias Alternera.Testing.PipelineTest

  setup do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    asker = member(tenant, "log_viewer")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "orders-to-erp")

    check = %{"id" => "a", "type" => "response_body", "operator" => "contains", "value" => "A-17"}

    test =
      pipeline_test!(pipeline, "takes the order", %{
        input: %{"method" => "POST", "url" => "http://crm.example/orders?token=hidden"},
        expectations: %{"combinator" => "and", "assertions" => [check]}
      })

    %{tenant: tenant, admin: admin, asker: asker, type: type, pipeline: pipeline, proving: test}
  end

  # In progress, with one scenario proven by the test and one by a note.
  defp request!(ctx, requester) do
    {:ok, request} = Submissions.start(ctx.tenant.id, requester, ctx.type.id, "Orders", %{}, [])
    {:ok, request} = Submissions.submit(request, requester, %{})
    {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, ctx.pipeline.id)
    {:ok, request} = Submissions.assign(request, ctx.admin, ctx.admin.id)
    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)

    {:ok, request} =
      ScenarioChanges.put_all(request, ctx.admin, [
        %{feature: "Orders", text: "Taken", test_ids: [ctx.proving.id]},
        %{feature: "Orders", text: "Printed", note: "At the warehouse"}
      ])

    [taken, printed] = Enum.map(request.scenario_changes, & &1["id"])
    %{request: request, taken: taken, printed: printed}
  end

  defp page(user, %{request: request}) do
    conn = log_in_user(build_conn(), user)
    {:ok, view, _html} = live(conn, "/requests/#{request.id}?tab=features")
    view
  end

  defp open(view, id), do: view |> element("#request-scenario-toggle-#{id}") |> render_click()

  test "the requester reads what each test does and says that it is right", ctx do
    made = request!(ctx, ctx.asker)
    view = page(ctx.asker, made)

    assert has_element?(view, "#request-agree-waits", "2 scenarios wait for your word")
    # Someone else's tests are read one by one.
    refute has_element?(view, "#request-agree-all")
    view |> element("#request-agree-show") |> render_click()

    test_row = "#request-scenario-test-#{made.taken}-#{ctx.proving.id}"
    assert has_element?(view, "#{test_row} [data-does]", "Sends POST /orders")
    assert has_element?(view, "#{test_row} [data-does]", "Checks: response body")
    # A viewer sees no recorded value.
    refute has_element?(view, "#request-features", "A-17")
    refute has_element?(view, "#request-features", "hidden")

    agree = "#request-scenario-agree-#{made.taken}"
    refute has_element?(view, "#{agree}[data-confirm]")
    view |> element(agree, "This test is right") |> render_click()
    refute has_element?(view, agree)
    assert has_element?(view, "#request-scenario-agreed-#{made.taken}", "this test is right")
    assert has_element?(view, "#request-scenario-#{made.taken} [data-state=not_run]")

    view
    |> element("#request-scenario-agree-#{made.printed}", "I have seen the note")
    |> render_click()

    assert has_element?(view, "#request-scenario-#{made.printed} [data-state=proven_by_note]")
    refute has_element?(view, "#request-agree")
  end

  test "a test changed since says so, and is agreed on again", ctx do
    made = request!(ctx, ctx.asker)
    proven!(made.request, ctx.asker)

    PipelineTest.update!(ctx.proving, %{expectations: %{"assertions" => []}},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    view = page(ctx.asker, made)
    open(view, made.taken)
    changed = "#request-scenario-changed-#{made.taken}"
    assert has_element?(view, changed, "Test changed since it was agreed")
    assert has_element?(view, changed, "takes the order")
    view |> element("#request-scenario-agree-#{made.taken}") |> render_click()
    refute has_element?(view, changed)
  end

  test "a word about a test changed while the page was open is refused", ctx do
    made = request!(ctx, ctx.asker)
    view = page(ctx.asker, made)
    open(view, made.taken)

    PipelineTest.update!(ctx.proving, %{expectations: %{"assertions" => []}},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    view |> element("#request-scenario-agree-#{made.taken}") |> render_click()
    assert render(view) =~ "it was changed while you looked at it"
    assert has_element?(view, "#request-scenario-agree-#{made.taken}")
  end

  test "with another tenant admin there, the builder waits for the requester", ctx do
    made = request!(ctx, ctx.asker)
    other = member(ctx.tenant, "tenant_admin")
    view = page(ctx.admin, made)
    open(view, made.taken)
    asker = Submissions.user_name(ctx.asker)
    assert has_element?(view, "#request-scenario-waits-#{made.taken}", "Waiting for #{asker}")
    assert has_element?(view, "#request-agree-others", asker)
    refute has_element?(view, "#request-scenario-agree-#{made.taken}")
    render_click(view, "agree_test", %{"key" => made.taken, "in-place" => "true"})
    assert has_element?(view, "#request-scenario-waits-#{made.taken}")
    assert has_element?(view, "#request-build-open[disabled]")
    assert has_element?(view, "#request-build-blocked", "once every changed scenario is proven")

    # The other admin does not build it, so they may.
    view = page(other, made)
    open(view, made.taken)
    assert has_element?(view, "#request-scenario-agree-#{made.taken}:not([data-confirm])")
  end

  test "the only tenant admin builds it: their word in the requester's place, asked first", ctx do
    made = request!(ctx, ctx.asker)
    view = page(ctx.admin, made)
    open(view, made.taken)
    asker = Submissions.user_name(ctx.asker)
    agree = "#request-scenario-agree-#{made.taken}"
    assert has_element?(view, "#{agree}[data-confirm*='Agree in place of #{asker}?']")
    assert has_element?(view, "#request-scenario-word-#{made.taken} [data-in-place]", asker)
    refute has_element?(view, "#request-agree-all")

    # Without the question answered, nothing is kept.
    render_click(view, "agree_test", %{"key" => made.taken})
    assert has_element?(view, agree)

    view |> element(agree) |> render_click()

    assert has_element?(
             view,
             "#request-scenario-agreed-#{made.taken}",
             "Agreed by #{Submissions.user_name(ctx.admin)}, who builds it, in place of #{asker}"
           )
  end

  test "who builds their own request agrees on all at once", ctx do
    made = request!(ctx, ctx.admin)
    view = page(ctx.admin, made)
    view |> element("#request-agree-all", "Both are right") |> render_click()
    refute has_element?(view, "#request-agree")
    result!(ctx.proving, :passed)
    view = page(ctx.admin, made)
    assert has_element?(view, "#request-build-open:not([disabled])")
  end

  test "a scenario that is in the spec already does not keep Build off", ctx do
    {:ok, spec} =
      Library.create(ctx.tenant.id, ctx.admin, %{name: "Orders", features: ["Orders"]})

    made = request!(ctx, ctx.admin)

    Alternera.Repo.query!("UPDATE intakes SET tests_first = false, spec_id = $2 WHERE id = $1", [
      Ecto.UUID.dump!(made.request.id),
      Ecto.UUID.dump!(spec.id)
    ])

    # Built without the rule, with nothing agreed on, then opened again.
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, made.request.id)
    {:ok, built} = Submissions.transition(request, ctx.admin, :built)
    {:ok, reopened} = Submissions.transition(built, ctx.admin, :in_progress)
    assert reopened.tests_first

    {:ok, _} =
      ScenarioChanges.put_all(reopened, ctx.admin, [
        %{feature: "Orders", text: "Billed", note: "Seen in the ledger"}
      ])

    view = page(ctx.admin, made)
    assert has_element?(view, "#request-build-open[disabled]")
    view |> element("#request-agree-all", "It is right") |> render_click()
    assert has_element?(view, "#request-build-open:not([disabled])")
  end

  test "a request from before the rule has none of it", ctx do
    made = request!(ctx, ctx.asker)

    Alternera.Repo.query!("UPDATE intakes SET tests_first = false WHERE id = $1", [
      Ecto.UUID.dump!(made.request.id)
    ])

    view = page(ctx.admin, made)
    open(view, made.taken)
    refute has_element?(view, "#request-agree")
    refute has_element?(view, "#request-scenario-word-#{made.taken}")
    assert has_element?(view, "#request-build-open:not([disabled])")
  end
end
