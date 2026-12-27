defmodule AlterneraWeb.Components.ReplayModalEnvironmentTest do
  @moduledoc """
  The Replay dialog's Environment select: which environment a send through
  the proxy runs in, and what the pipeline callout says it runs.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches, and the licence is
  # overridden for the whole node.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.DraftTokenFixtures
  alias Alternera.Licensing
  alias Alternera.Pipelines.Releases
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.Testing.Environment
  alias AlterneraWeb.Components.ReplayModal

  @pipeline %{id: "11111111-1111-7111-8111-111111111111", name: "erp", revision: 15}

  defmodule HostLive do
    @moduledoc false
    use AlterneraWeb, :live_view

    @impl true
    def mount(_params, %{"tenant_id" => tenant_id, "user" => user}, socket) do
      {:ok, assign(socket, tenant_id: tenant_id, user: user)}
    end

    @impl true
    def handle_event("open", %{"exchange" => exchange, "pipeline" => pipeline}, socket) do
      pipeline = pipeline && %{id: pipeline["id"], name: pipeline["name"], revision: 15}
      send_update(ReplayModal, id: "replay-modal", open_exchange: exchange, pipeline: pipeline)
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
    user = create_user(%{name: "Replay environment"})
    create_membership(user, tenant, "tenant_admin")
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    {:ok, tenant: tenant, user: user}
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: enabled?})
    )
  end

  test "a draft's exchange is sent again in the environment it ran in", ctx do
    licence(true)
    qa = environment!(ctx, "QA", :saves)
    pipeline = DraftTokenFixtures.pipeline!(ctx.tenant, "192.0.2.10", [])
    request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [pipeline])
    DraftTokenFixtures.draft!(request, ctx.user, pipeline, %{})
    token = %{"base" => "saved", "reference" => "456789ab", "request_id" => request.id}

    for {ran, run} <- [{"draft", "draft:#{request.id}"}, {"saved", "saved"}] do
      fact = Map.put(token, "ran", ran)

      exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: "GET",
          url: "http://192.0.2.10/parts/7",
          status_code: 200,
          client_ip: "127.0.0.1",
          environment_id: qa.id,
          metadata: %{"draft" => fact},
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, view, _html} =
        live_isolated(build_conn(), HostLive,
          session: %{"tenant_id" => ctx.tenant.id, "user" => ctx.user}
        )

      render_hook(view, "open", %{"exchange" => exchange.id, "pipeline" => nil})
      assert has_element?(view, "[id$=replay-run] option[value='#{run}'][selected]")
      assert has_element?(view, "[id$=replay-environment] option[value='#{qa.id}'][selected]")
      assert has_element?(view, "[id$=replay-runs-draft-callout]", "last saved")
    end
  end

  defp environment!(ctx, name, source) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: source}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp open(ctx, pipeline, environment_id \\ nil, extra \\ %{}) do
    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            method: "GET",
            url: "http://192.0.2.10/parts/7",
            status_code: 200,
            request_headers: %{"host" => "192.0.2.10"},
            response_headers: %{},
            client_ip: "127.0.0.1",
            requested_at: DateTime.utc_now(),
            environment_id: environment_id
          },
          extra
        )
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session: %{"tenant_id" => ctx.tenant.id, "user" => ctx.user}
      )

    render_hook(view, "open", %{"exchange" => exchange.id, "pipeline" => pipeline})
    render(view)
    view
  end

  defp choose(view, environment_id) do
    view
    |> form("#replay-modal-form")
    |> render_change(%{"_target" => ["run"], "run" => environment_id})
  end

  test "offers Saved alone without the licence", ctx do
    licence(false)
    dev = environment!(ctx, "Dev", :saves)
    {:ok, saved} = Environment.saved(ctx.tenant.id)
    view = open(ctx, @pipeline)

    assert has_element?(
             view,
             "#replay-run option[value='environment:#{saved.id}']",
             "Last saved version"
           )

    refute has_element?(view, "#replay-run optgroup")
    refute has_element?(view, "#replay-run option[value='environment:#{dev.id}']")
  end

  test "starts on the exchange's environment, and the callout follows the choice", ctx do
    licence(true)
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    dev = environment!(ctx, "Dev", :saves)
    qa = environment!(ctx, "QA", :releases)

    view = open(ctx, @pipeline, qa.id)

    assert has_element?(view, ~s|#replay-run option[value="environment:#{qa.id}"][selected]|)
    assert has_element?(view, "#replay-pipeline-callout", "Runs what QA serves")

    choose(view, "environment:#{dev.id}")
    assert has_element?(view, "#replay-pipeline-callout", "Runs saved revision 15")

    choose(view, "live")
    assert has_element?(view, ~s|#replay-run option[value="live"][selected]|)
    assert has_element?(view, "#replay-pipeline-callout", "Runs what is live")
  end

  test "an exchange in none starts on None, and a direct send has no environment", ctx do
    licence(true)
    environment!(ctx, "Dev", :saves)
    view = open(ctx, nil)

    assert has_element?(view, ~s|#replay-environment option[value=""][selected]|)

    view |> form("#replay-modal-form", %{"mode" => "direct"}) |> render_change()

    refute has_element?(view, "#replay-environment")
  end

  test "an id that is none of the tenant's environments is ignored", ctx do
    licence(true)
    qa = environment!(ctx, "QA", :releases)
    other = create_tenant()

    foreign =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Elsewhere", source: :saves}, tenant: other.id)
      |> Ash.create!(authorize?: false)

    view = open(ctx, @pipeline, qa.id)

    # Past the select's options, as a forged event would be.
    for forged <- [foreign.id, "not-a-uuid"] do
      view
      |> element("#replay-modal-form")
      |> render_change(%{"_target" => ["run"], "run" => "environment:#{forged}"})

      assert has_element?(view, ~s|#replay-run option[value="environment:#{qa.id}"][selected]|)
      assert has_element?(view, "#replay-pipeline-callout", "Runs what QA serves")
    end
  end

  test "an environment on another installation is not offered or taken", ctx do
    licence(true)
    qa = environment!(ctx, "QA", :releases)

    prod =
      Environment
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Prod", source: :releases, location: :remote, git_branch: "release/prod"},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    # Recorded there, the replay does not start in it.
    view = open(ctx, @pipeline, prod.id)

    assert has_element?(view, ~s|#replay-run option[value="environment:#{qa.id}"]|)
    refute has_element?(view, ~s|#replay-run option[value="environment:#{prod.id}"]|)
    assert has_element?(view, ~s|#replay-run option[value="live"][selected]|)

    # Past the select's options, as a forged event would be.
    view
    |> element("#replay-modal-form")
    |> render_change(%{"_target" => ["run"], "run" => "environment:#{prod.id}"})

    assert has_element?(view, ~s|#replay-run option[value="live"][selected]|)
  end

  test "through the reverse door the callout names the site's environment", ctx do
    licence(true)
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    qa = environment!(ctx, "QA", :releases)

    site =
      ReverseProxyTestHelpers.create_reverse_site!(ctx.tenant,
        hostname: "replay-env-#{System.unique_integer([:positive])}.test",
        upstream_port: 9
      )
      |> Ash.Changeset.for_update(:update, %{environment_id: qa.id},
        tenant: ctx.tenant.id,
        authorize?: false
      )
      |> Ash.update!()

    RequestEnvironment.forget_site(site.id)
    view = open(ctx, @pipeline, nil, %{direction: :reverse, reverse_site_id: site.id})

    assert has_element?(view, ~s|#replay-run option[value="live"][selected]|)
    assert has_element?(view, "#replay-pipeline-callout", "Runs what QA serves")

    # Saved, which follows saves, is offered there too.
    {:ok, saved} = Environment.saved(ctx.tenant.id)
    choose(view, "environment:#{saved.id}")
    assert has_element?(view, "#replay-pipeline-callout", "Runs the last saved version")
  end
end
