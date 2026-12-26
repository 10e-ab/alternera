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

  @pipeline %{"id" => "11111111-1111-7111-8111-111111111111", "name" => "erp", "revision" => 15}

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
