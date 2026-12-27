defmodule AlterneraWeb.RequestLive.EditDialogTest do
  @moduledoc """
  Edit on a request's page (`RequestLive.EditDialog`): who may be picked as
  the builder, one save for all of it, and what someone else changed while
  it was open.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Intakes.Particulars
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types

  setup do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin", "Ada Admin")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "desired_date", "label" => "Desired date", "type" => "date"},
        %{
          "key" => "priority",
          "label" => "Priority",
          "type" => "single_choice",
          "options" => ["Low", "High", "Critical"]
        }
      ])

    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Orders to the ERP")

    %{
      tenant: tenant,
      admin: admin,
      developer: member(tenant, "developer", "Dee Developer"),
      reader: member(tenant, "log_viewer", "Lou Reader"),
      request: request
    }
  end

  defp member(tenant, role, name) do
    user = create_user(%{name: name})
    create_membership(user, tenant, role)

    Ash.update!(user, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
  end

  defp open(user, request) do
    {:ok, view, _html} = live(log_in_user(build_conn(), user), "/requests/#{request.id}")
    view |> element("#request-edit") |> render_click()
    view
  end

  defp get(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    request
  end

  defp submitted(ctx) do
    answers = %{"desired_date" => "2027-02-01", "priority" => "Low"}
    {:ok, request} = Submissions.save(get(ctx), ctx.admin, %{answers: answers})
    {:ok, _} = Submissions.submit(request, ctx.admin, %{}, nil, nil)
    get(ctx)
  end

  test "the builder is picked by who may build, and saved with the rest", ctx do
    view = open(ctx.admin, ctx.request)

    assert has_element?(view, "#request_assignee_id option", "Nobody yet")
    assert has_element?(view, "#request_assignee_id option[value='#{ctx.admin.id}']", "Ada Admin")

    assert has_element?(
             view,
             "#request_assignee_id option[value='#{ctx.developer.id}']",
             "Dee Developer"
           )

    refute has_element?(view, "#request_assignee_id option[value='#{ctx.reader.id}']")

    view
    |> form("#request-edit-form",
      request: %{
        assignee_id: ctx.developer.id,
        title: "Orders, all of them",
        description: "Every order reaches the ERP.",
        desired_date: "2027-03-01",
        priority: "High"
      }
    )
    |> render_submit()

    refute has_element?(view, "#request-edit-modal")
    assert has_element?(view, "#request-builder", "Dee Developer")
    assert has_element?(view, "#request-title", "Orders, all of them")

    assert %{title: "Orders, all of them", description: "Every order reaches the ERP."} =
             saved = get(ctx)

    assert saved.assignee_id == ctx.developer.id
    assert %{"desired_date" => "2027-03-01", "priority" => "High"} = saved.answers
    assert Enum.any?(saved.events, &(&1.kind == :assigned))
  end

  test "after the submit it is one version, of what differs only", ctx do
    before = submitted(ctx)
    view = open(ctx.admin, before)

    view
    |> form("#request-edit-form", request: %{priority: "Critical", assignee_id: ctx.admin.id})
    |> render_submit()

    refute has_element?(view, "#request-edit-modal")
    saved = get(ctx)
    assert saved.version == before.version + 1
    assert saved.answers == Map.put(before.answers, "priority", "Critical")
    assert saved.assignee_id == ctx.admin.id

    view |> element("#request-edit") |> render_click()
    view |> form("#request-edit-form") |> render_submit()
    assert get(ctx).version == saved.version
  end

  test "what someone else changed meanwhile is told, and nothing is saved", ctx do
    before = submitted(ctx)
    view = open(ctx.admin, before)

    opened = Particulars.read(before)
    {:ok, _} = Particulars.save(before, ctx.developer, opened, %{"title" => "Theirs"})

    view
    |> form("#request-edit-form", request: %{title: "Mine", assignee_id: ctx.developer.id})
    |> render_submit()

    assert has_element?(view, "#request-edit-error", "Theirs")
    assert has_element?(view, "#request_title[value='Mine']")
    assert %{title: "Theirs", assignee_id: nil} = get(ctx)

    view |> form("#request-edit-form") |> render_submit()
    refute has_element?(view, "#request-edit-modal")
    assert get(ctx).title == "Mine"
    assert get(ctx).assignee_id == ctx.developer.id
  end

  test "a change of something else is no reason to refuse", ctx do
    before = submitted(ctx)
    view = open(ctx.admin, before)
    opened = Particulars.read(before)
    {:ok, _} = Particulars.save(before, ctx.developer, opened, %{"description" => "Theirs"})

    view |> form("#request-edit-form", request: %{title: "Mine"}) |> render_submit()
    assert %{title: "Mine", description: "Theirs"} = get(ctx)
  end

  test "a request needs a name", ctx do
    view = open(ctx.admin, ctx.request)
    view |> form("#request-edit-form", request: %{title: "  "}) |> render_submit()

    assert has_element?(view, "#request-edit-modal", "Give it a name.")
    assert get(ctx).title == "Orders to the ERP"

    # Also when the browser once marked the name as not typed in.
    view = open(ctx.admin, ctx.request)

    render_hook(view, "edit_request_typed", %{
      "request" => %{"title" => "Orders to the ERP", "_unused_title" => ""}
    })

    view |> form("#request-edit-form", request: %{title: ""}) |> render_submit()
    assert has_element?(view, "#request-edit-modal", "Give it a name.")
  end

  test "an answer of another kind under the same key is not shown, and kept", ctx do
    {:ok, type} =
      Types.create(ctx.tenant.id, ctx.admin, %{key: "loose", name: "Loose"}, [
        %{"key" => "desired_date", "label" => "When", "type" => "short_text"}
      ])

    {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Loose")
    answers = %{"desired_date" => "before Easter"}
    {:ok, request} = Submissions.save(request, ctx.admin, %{answers: answers})

    view = open(ctx.admin, request)
    refute has_element?(view, "#request_desired_date")
    view |> form("#request-edit-form", request: %{title: "Looser"}) |> render_submit()

    {:ok, saved} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    assert %{title: "Looser", answers: ^answers} = saved
  end

  test "who asked for it but may not build changes the rest, not the builder", ctx do
    {:ok, own} =
      Submissions.start(ctx.tenant.id, ctx.reader, ctx.request.intake_type_id, "Mine")

    view = open(ctx.reader, own)
    refute has_element?(view, "#request_assignee_id")
    assert has_element?(view, "#request-edit-fixed", "Nobody yet")

    render_hook(view, "save_edit_request", %{
      "request" => %{"title" => "Still mine", "assignee_id" => ctx.reader.id}
    })

    {:ok, own} = Submissions.get(ctx.tenant.id, ctx.admin, own.id)
    assert %{title: "Still mine", assignee_id: nil} = own

    # Someone else's: no button, and the event is refused.
    {:ok, view, _html} =
      live(log_in_user(build_conn(), ctx.reader), "/requests/#{ctx.request.id}")

    refute has_element?(view, "#request-edit")
    render_hook(view, "open_edit_request", %{})
    refute has_element?(view, "#request-edit-modal")
  end

  test "only someone who may build in the tenant is taken as the builder", ctx do
    outsider = create_user()

    for user <- [ctx.reader, outsider] do
      assert {:error, error} = Submissions.assign(ctx.request, ctx.admin, user.id)
      assert Exception.message(error) =~ "a tenant admin or a developer"
    end

    assert {:ok, %{assignee_id: id}} =
             Submissions.assign(ctx.request, ctx.admin, ctx.developer.id)

    assert id == ctx.developer.id
  end
end
