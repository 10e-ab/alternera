defmodule AlterneraWeb.RequestLive.DraftsTest do
  @moduledoc """
  A request's Draft section: who sees it, taking a draft of a linked
  pipeline, what a draft's row says, discarding one, what a built or
  declined request and one without a pipeline say, a draft changed
  elsewhere, and the refusal to mark a request as built while it holds one.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.RequestDraft
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.RequestLive.Components
  alias AlterneraWeb.RequestLive.Drafts, as: Section
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "orders-to-erp")

    ctx = %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      type: type,
      pipeline: pipeline
    }

    Map.put(ctx, :request, request!(ctx, [pipeline]))
  end

  defp request!(ctx, pipelines, status \\ :in_progress) do
    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "Orders by mail", %{}, [])

    for pipeline <- pipelines,
        do: {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, pipeline.id)

    set_status(request, status)
    fetch(ctx, request)
  end

  defp set_status(request, status),
    do: request |> Ecto.Changeset.change(status: status) |> Alternera.Repo.update!()

  defp fetch(ctx, request) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    request
  end

  defp take!(ctx, pipeline \\ nil) do
    {:ok, draft} = Drafts.take(ctx.request, (pipeline || ctx.pipeline).id, ctx.admin)
    draft
  end

  defp save_pipeline(pipeline, name) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{name: name})
    |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)
  end

  defp save_draft(ctx, draft, changes) do
    draft
    |> Ash.Changeset.for_update(:update, %{definition: Map.merge(draft.definition, changes)},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()
  end

  defp tag(value) do
    %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-part" => value}}]}
    }
  end

  defp open(ctx, request, tab \\ "draft") do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=#{tab}")
    view
  end

  defp as(ctx, role), do: %{ctx | conn: log_in_user(build_conn(), member(ctx.tenant, role))}

  defp drafts(ctx) do
    {:ok, drafts} = Drafts.for_request(ctx.request, ctx.admin)
    drafts
  end

  describe "the tab" do
    test "is a builder's, between Plan and Tasks, and everyone's once there is a draft", ctx do
      view = open(ctx, ctx.request)
      assert has_element?(view, "#request-drafts-lede", "The live pipeline stays as it is")

      build =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#request-tabs button[phx-value-tab]")
        |> LazyHTML.attribute("phx-value-tab")

      assert ["check", "plan", "draft", "work"] ==
               Enum.filter(build, &(&1 in ~w(check plan draft work)))

      viewer = as(ctx, "log_viewer")
      view = open(viewer, ctx.request)
      refute has_element?(view, "#request-tabs-draft")
      refute has_element?(view, "#request-drafts")
      assert has_element?(view, "#request-systems")

      draft = take!(ctx)
      assert has_element?(view, "#request-tabs-draft", "1")
      view = open(viewer, ctx.request)
      assert has_element?(view, "#request-draft-#{draft.id}-open")
      refute has_element?(view, "#request-draft-#{draft.id}-discard")
      refute has_element?(view, "#request-draft-take")

      # The last draft goes: who does not build the request goes back.
      :ok = Drafts.discard(draft, ctx.admin)
      assert_patch(view, "/requests/#{ctx.request.id}?tab=systems")
      refute has_element?(view, "#request-tabs-draft")
    end

    test "a member who may not write drafts cannot send the events either", ctx do
      draft = take!(ctx)
      other = pipeline!(ctx.tenant, "stock-to-shop")
      {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, other.id)

      view = open(as(ctx, "log_viewer"), ctx.request)
      render_hook(view, "take_draft", %{"pipeline" => other.id})
      assert render_hook(view, "discard_draft", %{"id" => draft.id}) =~ "Only a tenant admin"
      assert [%{draft: %{id: id}}] = drafts(ctx)
      assert id == draft.id
    end
  end

  describe "taking a draft" do
    test "of the one linked pipeline shows its row and leaves nothing to take", ctx do
      view = open(ctx, ctx.request)
      refute has_element?(view, "#request-tabs-draft", "1")
      view |> element("#request-draft-take", "Change orders-to-erp") |> render_click()

      assert [%{draft: draft}] = drafts(ctx)
      row = "#request-draft-#{draft.id}"
      assert has_element?(view, "#{row}-name", "orders-to-erp")
      assert has_element?(view, "#{row}-behind", "Up to date")
      assert has_element?(view, "#{row}-about", "nothing changed yet · not saved yet")
      assert has_element?(view, "#request-tabs-draft", "1")
      refute has_element?(view, "#request-draft-take")

      path = "/pipelines/#{ctx.pipeline.id}/flow?request_draft=#{ctx.request.id}"
      assert has_element?(view, ~s(#{row}-open[href="#{path}"]))
    end

    test "with several linked, picks one, and then offers the others", ctx do
      other = pipeline!(ctx.tenant, "stock-to-shop")
      third = pipeline!(ctx.tenant, "prices-to-shop")
      ctx = %{ctx | request: request!(ctx, [ctx.pipeline, other, third])}

      view = open(ctx, ctx.request)
      assert has_element?(view, "#request-draft-take [data-actions-trigger]", "Change a pipeline")
      view |> element("#request-draft-take-#{other.id}") |> render_click()
      assert [%{pipeline: %{name: "stock-to-shop"}}] = drafts(ctx)
      refute has_element?(view, "#request-draft-take-#{other.id}")

      assert has_element?(
               view,
               "#request-draft-take [data-actions-trigger]",
               "Change another pipeline"
             )

      assert has_element?(view, "#request-draft-take-#{third.id}")
    end

    test "a refusal is said on the page", ctx do
      other = pipeline!(ctx.tenant, "stock-to-shop")
      view = open(ctx, ctx.request)
      render_hook(view, "take_draft", %{"pipeline" => other.id})
      assert has_element?(view, "#request-error", "neither linked to the request")

      # Built on another page since this one was opened.
      set_status(ctx.request, :built)
      view |> element("#request-draft-take") |> render_click()
      assert has_element?(view, "#request-error", "neither built nor declined")
      assert has_element?(view, "#request-drafts-closed", "This request is built")
      assert drafts(ctx) == []
    end

    test "needs a pipeline", ctx do
      view = open(ctx, request!(ctx, []))
      assert has_element?(view, "#request-drafts-no-pipeline", "has no pipeline to change yet")
      assert has_element?(view, "#request-drafts-to-flows")
      assert has_element?(view, "#request-drafts-ask-link")
      refute has_element?(view, "#request-draft-take")
    end
  end

  describe "a draft's row" do
    test "says what changed, who saved it and how far behind it is", ctx do
      draft = take!(ctx)
      view = open(ctx, ctx.request)
      row = "#request-draft-#{draft.id}"

      # Saved elsewhere: the open page follows.
      save_draft(ctx, draft, %{"after" => [tag("2")]})
      about = view |> element("#{row}-about") |> render()
      assert about =~ "Copied from version #{ctx.pipeline.revision} on "
      assert about =~ "1 step changed"
      assert about =~ "last saved by "
      refute about =~ "not saved yet"

      renamed = save_pipeline(ctx.pipeline, "orders-to-erp-2")
      view = open(ctx, ctx.request)
      assert has_element?(view, "#{row}-behind.alternera-pill-amber", "1 version behind")
      assert has_element?(view, "#{row}-name", "orders-to-erp-2")

      save_pipeline(renamed, "orders-to-erp-3")
      assert has_element?(open(ctx, ctx.request), "#{row}-behind", "2 versions behind")
    end

    test "in words" do
      at = ~U[2026-12-25 10:00:00Z]

      draft = %RequestDraft{
        base_revision: 41,
        taken_at: at,
        saved_at: ~U[2026-12-26 10:00:00Z],
        saved_by_name: "admin@example.com"
      }

      assert Section.about(draft, %{steps: 3, settings: 0}) ==
               "Copied from version 41 on 25 Dec · 3 steps changed · last saved by admin@example.com, 26 Dec"

      assert Section.about(draft, %{steps: 3, settings: 1}) =~ "3 steps and 1 setting changed"
      assert Section.about(draft, %{steps: 0, settings: 2}) =~ "· 2 settings changed ·"

      assert Section.about(%{draft | saved_at: nil}, nil) ==
               "Copied from version 41 on 25 Dec · not saved yet"

      assert Section.behind_words(7) == "7 versions behind"
    end
  end

  test "a draft of another request changes nothing here", ctx do
    other = %{ctx | request: request!(ctx, [ctx.pipeline])}
    view = open(ctx, ctx.request)
    draft = take!(other)
    refute has_element?(view, "#request-draft-#{draft.id}")
    assert has_element?(view, "#request-draft-take")
  end

  test "a flow's pipeline link opens the draft the request holds of it", ctx do
    id = ctx.pipeline.id
    tenant_query = %{"tenant" => ctx.tenant.id}

    link = fn drafts ->
      render_component(&Components.flow_table/1,
        id: "flows",
        row_id: "flow",
        flows: [%{"name" => "Orders", "pipeline_id" => id}],
        systems: [],
        pipelines: [{id, "orders-to-erp"}],
        editable: false,
        href: &SystemsComponents.href(tenant_query, &1),
        drafts: Section.held(drafts)
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#flow-0-pipeline")
    end

    [href] = LazyHTML.attribute(link.([]), "href")
    assert href == "/pipelines/#{id}/flow?tenant=#{ctx.tenant.id}"

    take!(ctx)
    {:ok, drafts} = Drafts.for_request(ctx.request, ctx.admin)
    [href] = LazyHTML.attribute(link.(drafts), "href")
    uri = URI.parse(href)
    assert uri.path == "/pipelines/#{id}/flow"

    assert URI.decode_query(uri.query) ==
             %{"request_draft" => ctx.request.id, "tenant" => ctx.tenant.id}
  end

  describe "discarding a draft" do
    test "asks first, and offers the pipeline again", ctx do
      draft = take!(ctx)
      view = open(ctx, ctx.request)
      button = "#request-draft-#{draft.id}-discard"

      assert has_element?(view, "#{button}[data-confirm^='Discard the draft of orders-to-erp?']")
      view |> element(button) |> render_click()
      assert drafts(ctx) == []
      refute has_element?(view, "#request-draft-#{draft.id}")
      assert has_element?(view, "#request-draft-take")
      assert has_element?(view, "#request-drafts")
    end

    test "is not offered on a declined request, which keeps its drafts", ctx do
      draft = take!(ctx)
      set_status(ctx.request, :declined)
      view = open(ctx, ctx.request)

      assert has_element?(view, "#request-drafts-closed", "This request is declined. It keeps")
      assert has_element?(view, "#request-draft-#{draft.id}")
      refute has_element?(view, "#request-draft-#{draft.id}-discard")
      refute has_element?(view, "#request-draft-take")

      render_hook(view, "discard_draft", %{"id" => draft.id})
      assert has_element?(view, "#request-error", "the request is declined")
      assert [_kept] = drafts(ctx)
    end
  end

  defp update!(pipeline, changes) do
    pipeline
    |> Ash.Changeset.for_update(:update, changes)
    |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)
  end

  describe "bringing a draft up to date" do
    defp dialog(draft, part \\ ""), do: "#request-draft-#{draft.id}-update#{part}"

    defp press(view, selector), do: view |> element(selector) |> render_click()

    test "with nothing changed in both places", ctx do
      draft = save_draft(ctx, take!(ctx), %{"after" => [tag("2")]})
      view = open(ctx, ctx.request)
      refute has_element?(view, "#request-draft-#{draft.id}-up-to-date")

      update!(ctx.pipeline, %{description: "Sends them on"})
      view = open(ctx, ctx.request)
      press(view, "#request-draft-#{draft.id}-up-to-date")

      assert has_element?(view, dialog(draft, "-lede"), "Nothing was changed in both places")
      assert has_element?(view, dialog(draft, "-incoming"), "Sends them on")
      assert has_element?(view, dialog(draft, "-kept"), "tag")
      refute has_element?(view, dialog(draft, "-both"))

      press(view, dialog(draft, "-bring"))
      assert has_element?(view, dialog(draft, "-done"), "The draft is up to date with version 2")
      render_async(view, 5_000)
      assert has_element?(view, dialog(draft, "-tests"), "has no tests to run")
      press(view, dialog(draft, "-close"))
      refute has_element?(view, dialog(draft, "-dialog"))

      # The page behind it offers the next step.
      assert has_element?(view, "#request-draft-#{draft.id}-into-pipeline")
      refute has_element?(view, "#request-draft-#{draft.id}-up-to-date")
      assert [%{draft: %{definition: %{"description" => "Sends them on"}}}] = drafts(ctx)
    end

    test "asks for each thing changed in both places, with nothing chosen", ctx do
      draft = save_draft(ctx, take!(ctx), %{"after" => [tag("2")], "priority" => 7})
      update!(ctx.pipeline, %{after: [tag("3")], priority: 8})
      view = open(ctx, ctx.request)
      press(view, "#request-draft-#{draft.id}-up-to-date")

      assert has_element?(view, dialog(draft, "-chosen"), "0 of 2 chosen")
      refute has_element?(view, "#{dialog(draft)} [aria-checked=true]")
      assert has_element?(view, dialog(draft, "-bring[disabled]"))
      assert has_element?(view, dialog(draft, "-both-0-about"), "Priority")
      assert has_element?(view, dialog(draft, "-both-0-theirs"), "8")
      assert has_element?(view, dialog(draft, "-both-0-mine"), "7")

      press(view, dialog(draft, "-both-0-mine-pick"))
      assert has_element?(view, dialog(draft, "-chosen"), "1 of 2 chosen")
      assert has_element?(view, dialog(draft, "-bring[disabled]"))
      press(view, dialog(draft, "-both-1-theirs-pick"))
      refute has_element?(view, dialog(draft, "-bring[disabled]"))

      press(view, dialog(draft, "-bring"))
      render_async(view, 5_000)
      assert [%{behind: 0, draft: %{definition: definition}}] = drafts(ctx)
      assert definition["priority"] == 7

      assert [%{"settings" => %{"rewrites" => [%{"set" => %{"x-part" => "3"}}]}}] =
               definition["after"]
    end

    test "shows the pipeline again, with nothing chosen, when it was saved meanwhile", ctx do
      draft = save_draft(ctx, take!(ctx), %{"priority" => 7})
      update!(ctx.pipeline, %{priority: 8})
      view = open(ctx, ctx.request)
      press(view, "#request-draft-#{draft.id}-up-to-date")
      press(view, dialog(draft, "-both-0-mine-pick"))

      ctx.pipeline |> fresh() |> update!(%{priority: 9})
      press(view, dialog(draft, "-bring"))

      assert has_element?(view, dialog(draft, "-error"), "saved again while you looked")
      assert has_element?(view, dialog(draft, "-both-0-theirs"), "9")
      assert has_element?(view, dialog(draft, "-chosen"), "0 of 1 chosen")
      assert [%{behind: 2}] = drafts(ctx)
    end

    test "a choice finds that the pipeline was saved, and takes none along", ctx do
      draft = save_draft(ctx, take!(ctx), %{"priority" => 7, "description" => "draft"})
      update!(ctx.pipeline, %{priority: 8, description: "pipeline"})
      view = open(ctx, ctx.request)
      press(view, "#request-draft-#{draft.id}-up-to-date")
      press(view, dialog(draft, "-both-0-mine-pick"))

      ctx.pipeline |> fresh() |> update!(%{priority: 9})
      press(view, dialog(draft, "-both-1-mine-pick"))

      assert has_element?(view, dialog(draft, "-error"), "saved again while you looked")
      assert has_element?(view, dialog(draft, "-chosen"), "0 of 2 chosen")
    end

    test "a write refused for anything else keeps the choices", ctx do
      draft = save_draft(ctx, take!(ctx), %{"priority" => 7, "context" => [%{"name" => "part"}]})
      update!(ctx.pipeline, %{priority: 8, parameters: [%{"name" => "part"}]})
      view = open(ctx, ctx.request)
      press(view, "#request-draft-#{draft.id}-up-to-date")
      press(view, dialog(draft, "-both-0-mine-pick"))
      press(view, dialog(draft, "-bring"))

      assert has_element?(view, dialog(draft, "-error"))
      assert has_element?(view, dialog(draft, "-chosen"), "1 of 1 chosen")
      assert [%{behind: 1}] = drafts(ctx)
    end

    test "names the steps changed inside a loop the pipeline replaced", ctx do
      loop = &%{"id" => "each", "type" => "for_each", "settings" => &1}

      settings = %{
        "each" => %{"in" => "request_body", "path" => "$.items"},
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }

      own = &(settings |> loop.() |> Map.put("steps", [tag(&1)]))
      update!(ctx.pipeline, %{before: [own.("1")]})
      draft = save_draft(ctx, take!(ctx), %{"before" => [own.("2")]})
      other = pipeline!(ctx.tenant, "order-lines")

      update!(ctx.pipeline, %{before: [loop.(Map.put(settings, "pipeline_id", other.id))]})

      view = open(ctx, ctx.request)
      press(view, "#request-draft-#{draft.id}-up-to-date")
      assert has_element?(view, dialog(draft, "-both-0-mine"), "Changed inside it: tag")
      refute has_element?(view, dialog(draft, "-both-0-mine"), "No changes")
      refute has_element?(view, dialog(draft, "-both-0-theirs"), "Changed inside it")
    end

    test "is a writer's, on an open request", ctx do
      draft = take!(ctx)
      update!(ctx.pipeline, %{priority: 8})
      view = open(as(ctx, "log_viewer"), ctx.request)
      assert has_element?(view, "#request-draft-#{draft.id}")
      refute has_element?(view, dialog(draft))
      refute has_element?(view, "#request-draft-#{draft.id}-up-to-date")

      set_status(ctx.request, :declined)
      refute ctx |> open(ctx.request) |> has_element?(dialog(draft))
    end

    defp fresh(pipeline),
      do:
        Ash.get!(pipeline.__struct__, pipeline.id, authorize?: false, tenant: pipeline.tenant_id)
  end

  describe "putting a draft into its pipeline" do
    defp into(draft), do: "#request-draft-#{draft.id}-into-pipeline"

    test "makes it live at once, after asking", ctx do
      draft = save_draft(ctx, take!(ctx), %{"after" => [tag("2")]})
      view = open(ctx, ctx.request)

      assert has_element?(view, into(draft), "Make it live")
      assert has_element?(view, "#{into(draft)}[data-confirm*='changes at once']")
      assert has_element?(view, "#{into(draft)}[data-confirm*='tests written in the draft move']")

      html = view |> element(into(draft)) |> render_click()
      assert html =~ "The draft of orders-to-erp is live."
      assert drafts(ctx) == []
      refute has_element?(view, "#request-draft-#{draft.id}")
      assert [%{"settings" => %{"rewrites" => [%{"set" => %{"x-part" => "2"}}]}}] = after_of(ctx)
    end

    test "waits for the next release with release control on", ctx do
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.admin)
      draft = save_draft(ctx, take!(ctx), %{"after" => [tag("2")]})
      view = open(ctx, ctx.request)

      assert has_element?(view, into(draft), "Save into the pipeline")
      assert has_element?(view, "#{into(draft)}[data-confirm*='until the next release']")
      html = view |> element(into(draft)) |> render_click()
      assert html =~ "The next release makes it live."
      assert [_saved] = after_of(ctx)
    end

    test "while the draft is behind, it is brought up to date first", ctx do
      draft = take!(ctx)
      view = open(ctx, ctx.request)
      assert has_element?(view, into(draft))

      save_pipeline(ctx.pipeline, "orders-to-erp-2")
      # A click made before the page heard of the save.
      assert view |> element(into(draft)) |> render_click() =~ "The pipeline was saved once since"
      refute has_element?(view, into(draft))
      assert has_element?(view, "#request-draft-#{draft.id}-up-to-date", "Bring up to date")
      assert [_kept] = drafts(ctx)
    end

    test "warns of the pipelines a rename breaks, and goes on when pressed again", ctx do
      input = &%{"name" => &1, "type" => "text", "kind" => "input", "required" => false}

      update!(ctx.pipeline, %{parameters: [input.("part_no")]})

      call = %{
        "id" => "lookup",
        "plugin" => "call",
        "settings" => %{
          "pipeline_id" => to_string(ctx.pipeline.id),
          "inputs" => [%{"name" => "part_no", "value" => "42"}]
        }
      }

      update!(pipeline!(ctx.tenant, "order-lines"), %{before: [call]})
      draft = save_draft(ctx, take!(ctx), %{"parameters" => [input.("part")]})
      view = open(ctx, ctx.request)

      assert view |> element(into(draft)) |> render_click() =~ "that order-lines still uses"
      assert [_kept] = drafts(ctx)

      assert view |> element(into(draft)) |> render_click() =~
               "The draft of orders-to-erp is live."

      assert drafts(ctx) == []
    end

    test "says what happens to a pipeline the draft switches off" do
      draft = %{definition: %{"enabled" => false}}
      assert FlowRequestDraft.into_confirm("a", draft, false) =~ "no traffic runs it from then on"
      later = FlowRequestDraft.into_confirm("a", draft, true)
      assert later =~ "keeps running the released version until the next release"
      assert later =~ "switches the pipeline off"
    end

    test "a click made on an older draft than the one stored is refused", ctx do
      draft = take!(ctx)
      view = open(ctx, ctx.request)
      save_draft(ctx, draft, %{"after" => [tag("2")]})
      read = DateTime.to_iso8601(draft.updated_at)

      html = render_hook(view, "put_draft_into_pipeline", %{"id" => draft.id, "read" => read})
      assert html =~ "The draft was saved after this page read it."
      assert [_kept] = drafts(ctx)
    end

    test "is a writer's, on an open request", ctx do
      draft = take!(ctx)
      event = %{"id" => draft.id, "read" => DateTime.to_iso8601(draft.updated_at)}
      view = open(as(ctx, "log_viewer"), ctx.request)
      refute has_element?(view, into(draft))
      assert render_hook(view, "put_draft_into_pipeline", event) =~ "Only a tenant admin"

      set_status(ctx.request, :declined)
      view = open(ctx, ctx.request)
      refute has_element?(view, into(draft))
      render_hook(view, "put_draft_into_pipeline", event)
      assert [_kept] = drafts(ctx)
    end

    defp after_of(ctx) do
      opts = [authorize?: false, tenant: ctx.tenant.id]
      Ash.get!(Alternera.Pipelines.Pipeline, ctx.pipeline.id, opts).after
    end
  end

  describe "a request that holds a draft is not marked as built" do
    test "from the actions menu", ctx do
      take!(ctx)
      view = open(ctx, ctx.request)
      html = view |> element("#request-move-built") |> render_click()
      assert html =~ "Not moved: the request still has a draft of orders-to-erp"
      assert fetch(ctx, ctx.request).status == :in_progress
    end

    test "nor from the build dialog, which stays open and sends no message", ctx do
      draft = take!(ctx)
      view = open(ctx, ctx.request, "result")
      view |> element("#request-build-open") |> render_click()
      view |> form("#handover-form", %{"message" => "It runs."}) |> render_change()
      view |> form("#handover-form", %{"message" => "It runs."}) |> render_submit()

      assert has_element?(
               view,
               "#request-build-error",
               "Not built: the request still has a draft of orders-to-erp: put it into its pipeline, or discard it, first"
             )

      request = fetch(ctx, ctx.request)
      assert {request.status, request.handover_draft} == {:in_progress, "It runs."}
      assert {:ok, []} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})

      :ok = Drafts.discard(draft, ctx.admin)
      view |> form("#handover-form", %{"message" => "It runs."}) |> render_submit()
      assert fetch(ctx, ctx.request).status == :built
      assert {:ok, [_sent]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, request.id})
    end
  end
end
