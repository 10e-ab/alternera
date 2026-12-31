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
    request = fetch(ctx, request)
    if status == :in_progress, do: planned!(request, ctx.admin), else: request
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
    test "is a builder's, after Plan and Tasks, and everyone's once there is a draft", ctx do
      view = open(ctx, ctx.request)
      assert has_element?(view, "#request-drafts-lede", "The live pipeline stays as it is")

      build =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#request-tabs button[phx-value-tab]")
        |> LazyHTML.attribute("phx-value-tab")

      assert ["check", "plan", "work", "draft"] ==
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

    test "is there for an admin and a developer before the request is submitted", ctx do
      other = pipeline!(ctx.tenant, "stock-to-shop")
      ctx = %{ctx | request: request!(ctx, [ctx.pipeline, other], :draft)}

      for reader <- [ctx, as(ctx, "developer")] do
        view = open(reader, ctx.request, "systems")
        for tab <- ~w(check plan work), do: refute(has_element?(view, "#request-tabs-#{tab}"))
        view |> element("#request-tabs-draft") |> render_click()
        assert has_element?(view, "#request-draft-take-#{ctx.pipeline.id}", "orders-to-erp")

        # By its address, with the whole section working.
        view = open(reader, ctx.request)
        view |> element("#request-draft-take-#{other.id}", "stock-to-shop") |> render_click()
        assert [%{draft: draft, pipeline: %{name: "stock-to-shop"}}] = drafts(ctx)

        {:ok, flow, _html} =
          live(reader.conn, "/pipelines/#{other.id}/flow?request_draft=#{ctx.request.id}")

        assert has_element?(flow, "#pipeline-flow-request-draft", "no traffic runs it")

        view |> element("#request-draft-#{draft.id}-discard") |> render_click()
        assert drafts(ctx) == []
        # The last draft went, and the section stays for who may take one.
        assert has_element?(view, "#request-draft-take")
      end
    end

    test "is not there for a requester before the request is submitted, until it has a draft",
         ctx do
      requester = member(ctx.tenant, "log_viewer")

      {:ok, request} =
        Submissions.start(ctx.tenant.id, requester, ctx.type.id, "Stock by mail", %{}, [])

      {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, ctx.pipeline.id)
      reader = %{ctx | conn: log_in_user(build_conn(), requester)}

      view = open(reader, request)
      assert has_element?(view, "#request-tabs-systems")
      refute has_element?(view, "#request-tabs-draft")
      refute has_element?(view, "#request-drafts")

      take!(%{ctx | request: fetch(ctx, request)})
      assert has_element?(view, "#request-tabs-draft", "1")
      view = open(reader, request)
      assert has_element?(view, "#request-drafts")
      refute has_element?(view, "#request-draft-take")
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

  describe "Next step before the request is submitted" do
    setup ctx, do: %{request: request!(ctx, [ctx.pipeline], :draft)}

    defp answer!(ctx, request, answers \\ %{"purpose" => "Stop typing orders."}) do
      request |> Ecto.Changeset.change(answers: answers) |> Alternera.Repo.update!()
      fetch(ctx, request)
    end

    defp required!(ctx) do
      {:ok, type} =
        Types.create(ctx.tenant.id, ctx.admin, %{key: "strict", name: "Strict"}, [
          %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true},
          %{"key" => "note", "label" => "Note", "type" => "long_text"}
        ])

      request!(%{ctx | type: type}, [ctx.pipeline], :draft)
    end

    test "is to answer while a required answer is missing", ctx do
      request = required!(ctx)
      view = open(ctx, request, "systems")
      assert has_element?(view, "#request-next-step-headline", "Answer the questions")
      assert has_element?(view, "#request-missing li", "Purpose")
      refute has_element?(view, "#request-missing li", "Note")
      refute has_element?(view, "#submit-request")

      # With the required one in, an open optional one asks for nothing.
      view = open(ctx, answer!(ctx, request), "systems")
      assert has_element?(view, "#request-next-step-headline", "Submit the request")
      assert has_element?(view, "#submit-request")
      refute has_element?(view, "#request-missing")

      view = open(ctx, answer!(ctx, request, %{"purpose" => "a", "note" => "b"}), "systems")
      refute has_element?(view, "#request-missing")
    end

    test "is to submit, with a draft or without one", ctx do
      request = answer!(ctx, ctx.request)

      for reader <- [ctx, as(ctx, "developer")], tab <- ~w(systems draft) do
        view = open(reader, request, tab)
        assert has_element?(view, "#request-next-step-headline", "Submit the request")

        assert has_element?(
                 view,
                 "#request-step-submit-text",
                 "Then you approve it and start building."
               )

        assert has_element?(view, "#submit-request.alternera-btn-primary", "Submit")
        refute has_element?(view, "#request-next-draft-create")
        refute has_element?(view, "#request-missing")
      end

      take!(ctx)
      view = open(ctx, request)
      refute has_element?(view, "#request-next-draft-open")
      view |> element("#submit-request", "Submit") |> render_click()
      assert %{status: :submitted} = fetch(ctx, request)

      # One's own request has nothing to check: the flows, then the approval.
      assert has_element?(view, "#request-next-step-headline", "Write down the flows")
      assert has_element?(view, "#request-step-approve:not([data-done])")
    end

    test "says who checks it when the reader does not build it", ctx do
      other = member(ctx.tenant, "developer")

      assigned =
        ctx
        |> answer!(ctx.request)
        |> Ecto.Changeset.change(assignee_id: other.id)
        |> Alternera.Repo.update!()

      view = open(ctx, assigned, "systems")
      name = AlterneraWeb.RequestLive.Components.person_name(other, "")
      assert has_element?(view, "#request-step-submit-text", "#{name} then checks it")

      theirs = open(%{ctx | conn: log_in_user(build_conn(), other)}, assigned, "systems")
      assert has_element?(theirs, "#request-step-submit-text", "Then you approve it")

      requester = member(ctx.tenant, "log_viewer")

      {:ok, asked} =
        Submissions.start(ctx.tenant.id, requester, ctx.type.id, "Stock by mail", %{}, [])

      asked = answer!(ctx, asked)
      view = open(%{ctx | conn: log_in_user(build_conn(), requester)}, asked, "systems")
      assert has_element?(view, "#request-step-submit-text", "A tenant admin or a developer then")
      view |> element("#submit-request", "Submit") |> render_click()
      assert %{status: :submitted} = fetch(ctx, asked)
    end

    test "says who submits it to a reader who may neither change nor submit it", ctx do
      request = answer!(ctx, ctx.request)
      view = open(as(ctx, "log_viewer"), request, "systems")
      submit = "#request-step-submit[data-mine=false]"
      assert has_element?(view, submit, "#{Submissions.user_name(ctx.admin)} submits it.")
      refute has_element?(view, "#request-next-step button")
    end
  end

  describe "Next step while the request is built" do
    @create "#request-next-draft-create"

    defp started!(ctx, request, at \\ DateTime.utc_now()) do
      Alternera.Repo.insert!(%Alternera.Intakes.IntakeEvent{
        tenant_id: ctx.tenant.id,
        intake_id: request.id,
        kind: :status,
        from_status: :approved,
        to_status: :in_progress,
        actor_id: ctx.admin.id,
        inserted_at: at
      })
    end

    test "creates the draft and opens it", ctx do
      view = open(ctx, ctx.request, "systems")

      assert has_element?(
               view,
               "#request-next-step #request-next-step-headline",
               "Create a draft of orders-to-erp"
             )

      assert has_element?(view, "#request-step-draft-text", "The pipeline stays as it is")
      assert has_element?(view, @create <> ".alternera-btn-primary", "Create draft")
      refute has_element?(view, "#request-next-step .alternera-btn-primary:not(#{@create})")

      view |> element(@create) |> render_click()
      assert [%{pipeline: %{name: "orders-to-erp"}}] = drafts(ctx)
      item = "pipeline-flow:#{ctx.pipeline.id}?request_draft=#{ctx.request.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
      {:ok, flow, _html} = live(ctx.conn, AlterneraWeb.Workbench.item_path(item))
      assert has_element?(flow, "#pipeline-flow-request-draft")
    end

    test "asks to change a draft nothing was saved in, then no more", ctx do
      draft = take!(ctx)
      view = open(ctx, ctx.request, "systems")
      refute has_element?(view, @create)

      assert has_element?(
               view,
               "#request-next-step-headline",
               "Change the draft"
             )

      assert has_element?(
               view,
               ~s(#request-next-draft-open[href*="request_draft=#{ctx.request.id}"])
             )

      save_draft(ctx, draft, %{"before" => [tag("a")]})
      view = open(ctx, ctx.request, "systems")
      refute has_element?(view, "#request-next-draft-open")
      assert has_element?(view, "#request-step-live[aria-current=step] #request-next-put-in")
    end

    test "lists several pipelines, and takes the one the answers name", ctx do
      other = pipeline!(ctx.tenant, "stock-to-shop")
      request = request!(ctx, [ctx.pipeline, other])
      view = open(ctx, request, "systems")

      assert has_element?(
               view,
               "#request-next-step-headline",
               "Create a draft of orders-to-erp and stock-to-shop"
             )

      assert has_element?(view, "#{@create}-#{ctx.pipeline.id}", "orders-to-erp")
      view |> element("#{@create}-#{other.id}", "stock-to-shop") |> render_click()
      assert [%{pipeline: %{name: "stock-to-shop"}}] = drafts(%{ctx | request: request})

      {:ok, type} =
        Types.create(ctx.tenant.id, ctx.admin, %{key: "change", name: "Change"}, [
          %{"key" => "flow", "label" => "Flow to change", "type" => "pipeline"}
        ])

      ctx = %{ctx | type: type}
      answer = %{"flow" => %{"id" => other.id, "name" => "stock-to-shop"}}

      # Named in the answer alone; one linked beside it is asked for too.
      request = answer!(ctx, request!(ctx, []), answer)
      view = open(ctx, request, "systems")
      assert has_element?(view, "#request-next-step-headline", "Create a draft of stock-to-shop")
      view |> element(@create) |> render_click()
      assert [%{pipeline: %{name: "stock-to-shop"}}] = drafts(%{ctx | request: request})

      view = open(ctx, answer!(ctx, request!(ctx, [ctx.pipeline]), answer), "systems")
      both = "Create a draft of orders-to-erp and stock-to-shop"
      assert has_element?(view, "#request-next-step-headline", both)
    end

    test "is gone once the pipeline was saved since the building started", ctx do
      started!(ctx, ctx.request, DateTime.add(DateTime.utc_now(), 60))
      assert has_element?(open(ctx, ctx.request, "systems"), @create)

      request = request!(ctx, [ctx.pipeline])
      started!(ctx, request)
      save_pipeline!(ctx.pipeline, "orders-to-erp-2")
      view = open(ctx, request, "systems")
      refute has_element?(view, @create)
      assert has_element?(view, "#request-build-open")
    end

    test "is for the builder alone, and not before the building starts", ctx do
      refute has_element?(open(as(ctx, "log_viewer"), ctx.request, "systems"), @create)

      other = member(ctx.tenant, "developer")

      ctx.request
      |> Ecto.Changeset.change(assignee_id: other.id)
      |> Alternera.Repo.update!()

      refute has_element?(open(ctx, ctx.request, "systems"), @create)
      theirs = open(%{ctx | conn: log_in_user(build_conn(), other)}, ctx.request, "systems")
      assert has_element?(theirs, @create)

      approved = request!(ctx, [ctx.pipeline], :approved)
      view = open(ctx, approved, "systems")
      refute has_element?(view, @create)
      assert has_element?(view, "#request-start-building", "Start building")
    end

    test "a refusal is shown on the page", ctx do
      view = open(ctx, ctx.request, "systems")
      set_status(ctx.request, :declined)
      view |> element(@create) |> render_click()
      assert has_element?(view, "#request-error", "neither built nor declined")
      assert drafts(ctx) == []
    end
  end

  describe "taking a draft" do
    test "of the one linked pipeline shows its row and leaves nothing to take", ctx do
      view = open(ctx, ctx.request)
      refute has_element?(view, "#request-tabs-draft", "1")
      view |> element("#request-draft-take", "Create a draft") |> render_click()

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
      assert has_element?(view, "#request-draft-take [data-actions-trigger]", "Create a draft")
      view |> element("#request-draft-take-#{other.id}") |> render_click()
      assert [%{pipeline: %{name: "stock-to-shop"}}] = drafts(ctx)
      refute has_element?(view, "#request-draft-take-#{other.id}")

      assert has_element?(
               view,
               "#request-draft-take [data-actions-trigger]",
               "Create another draft"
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

    test "needs a pipeline: the section says where it starts", ctx do
      request = request!(ctx, [])
      view = open(ctx, request)
      assert has_element?(view, "#request-drafts-no-pipeline", "Write down the flow")
      refute has_element?(view, "#request-draft-take")

      request |> Ecto.Changeset.change(flows: [%{"name" => "Orders"}]) |> Alternera.Repo.update!()
      view = open(ctx, request)
      assert has_element?(view, "#request-drafts-no-pipeline", "It starts from the next step.")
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

      renamed = save_pipeline!(ctx.pipeline, "orders-to-erp-2")
      view = open(ctx, ctx.request)
      assert has_element?(view, "#{row}-behind.alternera-pill-amber", "1 version behind")
      assert has_element?(view, "#{row}-name", "orders-to-erp-2")

      save_pipeline!(renamed, "orders-to-erp-3")
      assert has_element?(open(ctx, ctx.request), "#{row}-behind", "2 versions behind")
    end

    test "a save made with a conversation's key is the assistant's, not the key's name", ctx do
      draft = take!(ctx)

      # The key the assistant acts with rides on the actor's metadata; its
      # name is "assistant:" and the conversation's id.
      conversation_id = Ash.UUID.generate()

      assistant =
        Ash.Resource.put_metadata(ctx.admin, :api_key, %{
          name: "assistant:#{conversation_id}",
          conversation_id: conversation_id,
          role: :tenant_admin,
          tenant_id: ctx.tenant.id
        })

      saved =
        draft
        |> Ash.Changeset.for_update(
          :update,
          %{definition: Map.merge(draft.definition, %{"after" => [tag("2")]})},
          actor: assistant,
          tenant: ctx.tenant.id
        )
        |> Ash.update!()

      assert saved.saved_by_name == "the assistant"

      about = ctx |> open(ctx.request) |> element("#request-draft-#{draft.id}-about") |> render()
      assert about =~ "last saved by the assistant, "
      refute about =~ conversation_id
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
    tenant_query = %{"tenant_id" => ctx.tenant.id}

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
    # A click adds the page's tenant (live_link_urls.js).
    assert href == "/pipelines/#{id}/flow"

    take!(ctx)
    {:ok, drafts} = Drafts.for_request(ctx.request, ctx.admin)
    [href] = LazyHTML.attribute(link.(drafts), "href")
    uri = URI.parse(href)
    assert uri.path == "/pipelines/#{id}/flow"

    assert URI.decode_query(uri.query) == %{"request_draft" => ctx.request.id}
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

      save_pipeline!(ctx.pipeline, "orders-to-erp-2")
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
      render_hook(view, "open_build", %{})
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
