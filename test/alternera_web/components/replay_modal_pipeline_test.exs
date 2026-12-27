defmodule AlterneraWeb.Components.ReplayModalPipelineTest do
  @moduledoc """
  The Replay dialog opened from a pipeline's page, and on a reverse site's
  exchange: the pipeline's pill and warning, the door the send goes by, and
  what the panel says of the pipeline's run. Nothing here sends a request:
  the end-to-end path is `test/integration/replay_pipeline_run_test.exs`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.DraftTokenFixtures
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.Components.ReplayModal

  defmodule HostLive do
    @moduledoc false
    use AlterneraWeb, :live_view

    @impl true
    def mount(_params, %{"tenant_id" => tenant_id, "user" => user}, socket) do
      {:ok, assign(socket, tenant_id: tenant_id, user: user)}
    end

    @impl true
    def handle_event("open", %{"exchange" => exchange} = params, socket) do
      send_update(
        ReplayModal,
        [id: "replay-modal", open_exchange: exchange] ++
          case params["pipeline"] do
            nil ->
              []

            %{"id" => id, "name" => name, "revision" => revision} ->
              [
                pipeline: %{id: id, name: name, revision: revision},
                draft?: params["draft"] == "true"
              ]
          end
      )

      {:noreply, socket}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={ReplayModal}
        id="replay-modal"
        tenant_id={@tenant_id}
        current_user={@user}
        notify_close={true}
        notify_run={true}
      />
      """
    end
  end

  setup do
    tenant = create_tenant()
    user = create_user(%{name: "Replay pipeline"})
    create_membership(user, tenant, "tenant_admin")
    {:ok, tenant: tenant, user: user}
  end

  defp exchange(tenant, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "PUT",
          url: "http://192.0.2.10/parts/7",
          status_code: 200,
          request_headers: %{"host" => "192.0.2.10"},
          response_headers: %{},
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp host(ctx) do
    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session: %{"tenant_id" => ctx.tenant.id, "user" => ctx.user}
      )

    view
  end

  defp open(view, exchange, pipeline \\ nil, draft? \\ false) do
    params = %{"exchange" => exchange.id, "draft" => to_string(draft?)}
    params = if pipeline, do: Map.put(params, "pipeline", pipeline), else: params
    render_hook(view, "open", params)
    render(view)
    view
  end

  # An exchange that ran `request`'s drafts of `pipelines`.
  defp ran_drafts(ctx, request, pipelines) do
    fact = %{"ran" => "draft", "request_id" => request.id, "reference" => "456789ab"}
    ran = exchange(ctx.tenant, %{metadata: %{"draft" => fact}})

    for pipeline <- pipelines do
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: ran.id,
        method: "PUT",
        original_url: ran.url,
        transformed_url: ran.url,
        conditions_matched: true,
        summary: %{"draft_run" => true},
        execution_time_us: 10,
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
    end

    ran
  end

  defp two_drafts(ctx) do
    [first, second] =
      for _ <- 1..2, do: DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])

    request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [first, second])

    drafts =
      for pipeline <- [first, second],
          do: DraftTokenFixtures.draft!(request, ctx.user, pipeline, %{})

    {request, [first, second], drafts}
  end

  @pipeline %{"id" => "11111111-1111-7111-8111-111111111111", "name" => "erp", "revision" => 15}

  describe "an exchange that ran a draft" do
    test "from the monitor says that the draft is gone and what runs instead", ctx do
      draft = %{"ran" => "draft", "request_id" => Ecto.UUID.generate(), "reference" => "456789ab"}
      ran = exchange(ctx.tenant, %{metadata: %{"draft" => draft}})
      view = ctx |> host() |> open(ran)
      assert has_element?(view, "[id$=replay-draft-callout]", "is gone")
      assert has_element?(view, "[id$=replay-draft-callout]", "Draft of 456789ab")
      assert has_element?(view, "[id$=replay-draft-callout]", "runs what is live")
      refute has_element?(view, "[id$=replay-run]")

      view = ctx |> host() |> open(exchange(ctx.tenant))
      refute has_element?(view, "[id$=replay-draft-callout]")
      refute has_element?(view, "[id$=replay-run]")
    end

    test "from the monitor starts on that draft while its request is open", ctx do
      pipeline = DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])
      request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [pipeline])
      draft = DraftTokenFixtures.draft!(request, ctx.user, pipeline, %{})
      fact = %{"ran" => "draft", "request_id" => request.id, "reference" => "456789ab"}
      view = ctx |> host() |> open(exchange(ctx.tenant, %{metadata: %{"draft" => fact}}))

      assert has_element?(view, "[id$=replay-run] option[value='draft:#{request.id}'][selected]")
      assert has_element?(view, "[id$=replay-runs-draft-callout]", "Retry a line")
      refute has_element?(view, "[id$=replay-draft-callout]")
      refute has_element?(view, "select[name=mode]")

      form = element(view, "form[phx-submit]")
      render_change(form, %{"_target" => ["run"], "run" => "live"})
      assert has_element?(view, "[id$=replay-draft-callout]", "Pick it under Run")
      assert has_element?(view, "[id$=replay-draft-callout]", "what is live")
      refute has_element?(view, "[id$=replay-runs-draft-callout]")
      render_change(form, %{"_target" => ["run"], "run" => "draft:#{request.id}"})

      # Gone between the look and the send: refused, never sent to Live.
      Ash.destroy!(draft, authorize?: false, tenant: ctx.tenant.id)
      render_submit(form)
      assert render(view) =~ "The draft is no longer there, so nothing was sent."
    end

    test "that a closed request holds is not offered from the monitor", ctx do
      pipeline = DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])
      request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [pipeline])
      DraftTokenFixtures.draft!(request, ctx.user, pipeline, %{})

      Alternera.Repo.query!("UPDATE intakes SET status = 'declined' WHERE id = $1", [
        Ecto.UUID.dump!(request.id)
      ])

      fact = %{"ran" => "draft", "request_id" => request.id, "reference" => "456789ab"}
      view = ctx |> host() |> open(exchange(ctx.tenant, %{metadata: %{"draft" => fact}}))
      assert has_element?(view, "[id$=replay-draft-callout]", "is gone")
      refute has_element?(view, "[id$=replay-run]")
    end

    test "or was refused says that nothing ran and what this send runs", ctx do
      fact = %{"refused" => "the token is not known"}
      view = ctx |> host() |> open(exchange(ctx.tenant, %{metadata: %{"draft" => fact}}))
      callout = "[id$=replay-draft-callout]"
      assert has_element?(view, callout, "This call was refused")
      assert has_element?(view, callout, "without its Alternera-Draft header")
      assert has_element?(view, callout, "runs what is live")
      refute has_element?(view, "[id$=replay-run]")
    end

    test "is not offered when one of the drafts that ran is gone", ctx do
      {request, pipelines, [gone, _held]} = two_drafts(ctx)
      ran = ran_drafts(ctx, request, pipelines)
      view = ctx |> host() |> open(ran)
      assert has_element?(view, "option[value='draft:#{request.id}'][selected]")

      # Gone after the look: the send is refused, though one draft is left.
      Ash.destroy!(gone, authorize?: false, tenant: ctx.tenant.id)
      view |> element("form[phx-submit]") |> render_submit()
      assert render(view) =~ "The draft is no longer there, so nothing was sent."

      view = ctx |> host() |> open(ran)
      assert has_element?(view, "[id$=replay-draft-callout]", "is gone")
      refute has_element?(view, "[id$=replay-run]")
    end

    test "is refused from the monitor once it is switched off or private", ctx do
      {request, [first, second], [draft, _other]} = two_drafts(ctx)
      ran = ran_drafts(ctx, request, [first])

      for {changes, why} <- [
            {%{enabled: false}, "switches the pipeline off"},
            {%{private: true}, "makes the pipeline private"}
          ] do
        DraftTokenFixtures.save_draft!(draft, ctx.user, first, changes)
        view = ctx |> host() |> open(ran)
        view |> element("form[phx-submit]") |> render_submit()
        assert render(view) =~ why
      end

      assert second.enabled
    end

    test "of another pipeline is not called gone on this one's page", ctx do
      pipeline = DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])
      beside = DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])
      request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [pipeline])
      DraftTokenFixtures.draft!(request, ctx.user, pipeline, %{})
      ran = ran_drafts(ctx, request, [pipeline])
      named = %{"id" => beside.id, "name" => beside.name, "revision" => 1}

      view = ctx |> host() |> open(ran, named)
      callout = "[id$=replay-draft-callout]"
      refute has_element?(view, callout, "is gone")
      assert has_element?(view, callout, "It is not a draft of this pipeline")
      assert has_element?(view, callout, "This send runs what is live")
    end

    test "of another tenant is never offered", ctx do
      other = create_tenant()
      admin = create_user(%{name: "Other admin"})
      create_membership(admin, other, "tenant_admin")
      pipeline = DraftTokenFixtures.pipeline!(other, "192.0.2.10", [])
      request = DraftTokenFixtures.request!(other, admin, [pipeline])
      DraftTokenFixtures.draft!(request, admin, pipeline, %{})

      view = ctx |> host() |> open(ran_drafts(ctx, request, []))
      assert has_element?(view, "[id$=replay-draft-callout]", "is gone")
      refute has_element?(view, "[id$=replay-run]")
    end

    test "whose body was not recorded is not sent without it", ctx do
      fact = %{"refused" => "the token is not known"}
      headers = %{"host" => "192.0.2.10", "content-length" => "12"}
      attrs = %{metadata: %{"draft" => fact}, request_headers: headers}
      view = ctx |> host() |> open(exchange(ctx.tenant, attrs))
      assert has_element?(view, "[id$=replay-copy-body-callout]", "was not recorded")
      view |> element("form[phx-submit]") |> render_submit()
      assert render(view) =~ "body was not recorded: write one, or clear it"

      view |> element("[id$=replay-copy-body-clear]") |> render_click()
      refute has_element?(view, "[id$=replay-copy-body-callout]")
    end

    test "on the pipeline's page starts on that draft while its request is open", ctx do
      pipeline = DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])
      request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [pipeline])
      draft = DraftTokenFixtures.draft!(request, ctx.user, pipeline, %{})
      fact = %{"ran" => "draft", "request_id" => request.id, "reference" => "456789ab"}
      ran = exchange(ctx.tenant, %{metadata: %{"draft" => fact}})
      named = %{"id" => pipeline.id, "name" => pipeline.name, "revision" => 1}

      view = ctx |> host() |> open(ran, named)
      assert has_element?(view, "option[value='draft:#{request.id}'][selected]")
      refute has_element?(view, "[id$=replay-draft-callout]")

      Ash.destroy!(draft, authorize?: false, tenant: ctx.tenant.id)
      view = ctx |> host() |> open(ran, named)
      assert has_element?(view, "option[value=live][selected]")
      assert has_element?(view, "[id$=replay-draft-callout]", "what is live")
    end
  end

  describe "the way through" do
    test "a forward exchange offers the proxy and the Record box", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant))

      assert has_element?(view, "option[value=proxy]", "Through proxy")
      assert has_element?(view, "input[name=record_exchange]")
    end

    test "a reverse exchange goes through the site, and its recording is not asked", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant, %{direction: :reverse}))

      assert has_element?(view, "option[value=proxy]", "Through the reverse site")
      refute has_element?(view, "input[name=record_exchange]")
    end

    test "a change of the form keeps a reverse exchange recorded", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant, %{direction: :reverse}))

      view |> form("#replay-modal-form", %{"method" => "POST"}) |> render_change()

      assert modal(view).record_exchange == true
    end
  end

  describe "opened with a pipeline" do
    test "the title row names it, and an unsafe method warns", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant), @pipeline)

      assert has_element?(view, "#replay-pipeline-pill", "erp")
      assert has_element?(view, "#replay-pipeline-source", "from execution of")
      assert has_element?(view, "#replay-pipeline-callout", "PUT reaches the real upstream")
      assert has_element?(view, "#replay-pipeline-callout", "Runs saved revision 15")
    end

    test "a safe method does not warn of the upstream, and says the revision", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant, %{method: "GET"}), @pipeline)

      refute has_element?(view, "#replay-pipeline-callout", "reaches the real upstream")
      assert has_element?(view, "#replay-pipeline-callout", "Runs saved revision 15")
    end

    test "a direct send runs no pipeline, and says so", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant), @pipeline)

      view |> form("#replay-modal-form", %{"mode" => "direct"}) |> render_change()

      assert has_element?(view, "#replay-pipeline-callout", "reaches the real upstream")
      refute has_element?(view, "#replay-pipeline-callout", "Runs saved revision")
    end

    test "an open draft is said not to be live", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant), @pipeline, true)

      assert has_element?(view, "#replay-pipeline-callout", "Your draft is not live")
    end

    test "Run offers the unsaved changes only while there are any", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant), @pipeline)
      assert has_element?(view, "#replay-run option[value=live][selected]", "Live pipeline")
      refute has_element?(view, "#replay-run option[value=unsaved]")

      open(view, exchange(ctx.tenant), @pipeline, true)

      view
      |> form("#replay-modal-form", %{"run" => "unsaved"})
      |> render_change(%{"_target" => ["run"]})

      assert has_element?(view, "#replay-run option[value=unsaved][selected]")
      assert has_element?(view, "#replay-pipeline-callout", "changes not saved yet")
      refute has_element?(view, "input[name=record_exchange]")
      refute has_element?(view, "select[name=mode]")

      # The box, drawn again, is as it was.
      view
      |> form("#replay-modal-form", %{"run" => "live"})
      |> render_change(%{"_target" => ["run"]})

      assert has_element?(view, "input[name=record_exchange][checked]")
    end

    test "a direct send has no Run, as no pipeline runs", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant), @pipeline)
      view |> form("#replay-modal-form", %{"mode" => "direct"}) |> render_change()
      refute has_element?(view, "#replay-run")
    end

    test "a later open with no pipeline clears it", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant), @pipeline, true)

      open(view, exchange(ctx.tenant))

      refute has_element?(view, "#replay-pipeline-pill")
      refute has_element?(view, "#replay-pipeline-callout")
      assert modal(view).pipeline == nil
      assert modal(view).draft? == false
    end

    test "opened with no pipeline there is no pipeline's panel", ctx do
      view = ctx |> host() |> open(exchange(ctx.tenant))

      refute has_element?(view, "#replay-pipeline-pill")
      refute has_element?(view, "#replay-pipeline-callout")
    end
  end

  describe "the run panel" do
    defp panel(run) do
      render_component(&ReplayModal.run_panel/1,
        run: run,
        pipeline: %{id: "p1", name: "erp", revision: 15},
        current_user: nil,
        myself: nil
      )
      |> LazyHTML.from_fragment()
    end

    defp has?(document, selector), do: not Enum.empty?(LazyHTML.query(document, selector))

    defp execution(attrs \\ %{}) do
      Map.merge(
        %{
          id: "e1",
          tenant_id: nil,
          pipeline_id: "p1",
          pipeline_revision: 15,
          inserted_at: DateTime.utc_now(),
          execution_time_us: 182_000,
          success: true,
          summary: %{"steps" => [%{"id" => "tag", "plugin" => "rewrite", "outcome" => "applied"}]}
        },
        attrs
      )
    end

    test "while it looks" do
      assert has?(panel(:looking), "#replay-run-looking")
    end

    test "it ran: revision, steps and the way to the flow" do
      document = panel({:ran, %{exchange_id: "x1", execution: execution(), others: []}})

      assert has?(document, "#replay-run-ran")
      assert LazyHTML.text(document) =~ "Pipeline"
      assert LazyHTML.text(document) =~ "revision 15"
      assert has?(document, "[data-step-outcome]")
      assert has?(document, "#replay-run-show")
    end

    test "a failed run says so in words" do
      document =
        panel({:ran, %{exchange_id: "x1", execution: execution(%{success: false}), others: []}})

      assert has?(document, "#replay-run-outcome.alternera-pill-orange")
      assert LazyHTML.text(document) =~ "failed"
    end

    test "it did not run: why it may not have, who did, and no way to the flow" do
      other = %{pipeline_id: "p2", pipeline: %{name: "catch-all"}}
      document = panel({:not_run, %{exchange_id: "x1", others: [other]}})

      assert has?(document, "#replay-run-not-run")
      assert LazyHTML.text(document) =~ "did not run"
      assert LazyHTML.text(document) =~ "catch-all"
      refute has?(document, "#replay-run-show")
    end

    test "not found: a link to the pipeline's Executions" do
      document = panel(:not_found)

      assert has?(document, "#replay-run-not-found")
      assert has?(document, "a#replay-run-executions")
    end

    test "nothing without a run" do
      refute has?(panel(nil), "[id^=replay-run]")
    end
  end

  describe "the result of the search for the run" do
    defp socket(assigns) do
      %Phoenix.LiveView.Socket{
        assigns:
          Map.merge(
            %{__changed__: %{}, id: "replay-modal", notify_close: true, notify_run: true},
            assigns
          )
      }
    end

    test "is taken for the send it belongs to" do
      found = {:ran, %{exchange_id: "x1", execution: %{}, others: []}}
      socket = socket(%{trace_id: "t1", run: :looking})

      assert {:noreply, %{assigns: %{run: ^found}}} =
               ReplayModal.handle_async(:find_run, {:ok, {"t1", found}}, socket)
    end

    test "of an older send is dropped" do
      socket = socket(%{trace_id: "t2", run: :looking})

      assert {:noreply, %{assigns: %{run: :looking}}} =
               ReplayModal.handle_async(:find_run, {:ok, {"t1", :not_found}}, socket)
    end

    test "that crashed reads as not found" do
      socket = socket(%{trace_id: "t1", run: :looking})

      assert {:noreply, %{assigns: %{run: :not_found}}} =
               ReplayModal.handle_async(:find_run, {:exit, :boom}, socket)
    end
  end

  describe "Show on the flow" do
    defp ran_socket do
      socket(%{
        open: true,
        trace_id: "t1",
        pipeline: %{id: "p1", name: "erp", revision: 15},
        run: {:ran, %{exchange_id: "x1", execution: %{}, others: []}}
      })
    end

    test "tells the host and closes" do
      assert {:noreply, %{assigns: %{open: false}}} =
               ReplayModal.handle_event("show_run", %{}, ran_socket())

      assert_received {ReplayModal, :show_run, "replay-modal",
                       %{pipeline_id: "p1", exchange_id: "x1"}}

      assert_received {ReplayModal, :closed, "replay-modal"}
    end

    test "does nothing when the pipeline did not run" do
      socket = %{ran_socket() | assigns: %{ran_socket().assigns | run: :not_found}}

      assert {:noreply, %{assigns: %{open: true}}} =
               ReplayModal.handle_event("show_run", %{}, socket)

      refute_received {ReplayModal, :show_run, _, _}
    end
  end

  defp modal(view) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, "replay-modal", assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end
end
