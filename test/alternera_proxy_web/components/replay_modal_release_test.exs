defmodule AlterneraProxyWeb.Components.ReplayModalReleaseTest do
  @moduledoc """
  The Replay dialog's release preview box.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.Components.ReplayModal

  @pipeline %{id: "11111111-1111-7111-8111-111111111111", name: "erp", revision: 15}

  defmodule HostLive do
    @moduledoc false
    use AlterneraProxyWeb, :live_view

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
    user = create_user(%{name: "Replay release"})
    create_membership(user, tenant, "tenant_admin")
    {:ok, tenant: tenant, user: user}
  end

  defp open(ctx, pipeline) do
    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        method: "GET",
        url: "http://192.0.2.10/parts/7",
        status_code: 200,
        request_headers: %{"host" => "192.0.2.10"},
        response_headers: %{},
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session: %{"tenant_id" => ctx.tenant.id, "user" => ctx.user}
      )

    render_hook(view, "open", %{"exchange" => exchange.id, "pipeline" => pipeline})
    render(view)
    view
  end

  test "is not offered without release control", ctx do
    refute has_element?(open(ctx, @pipeline), "#replay-release-preview")
  end

  test "starts on from a pipeline, and the callout follows it", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    view = open(ctx, @pipeline)

    assert has_element?(view, "#replay-release-preview[checked]")
    assert has_element?(view, "#replay-pipeline-callout", "Runs the saved pipelines")

    view
    |> form("#replay-modal-form")
    |> render_change(%{"_target" => ["release_preview"], "release_preview" => "false"})

    refute has_element?(view, "#replay-release-preview[checked]")
    assert has_element?(view, "#replay-pipeline-callout", "Runs what is live")
  end

  test "the callout names the release the preview is aimed at", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(tenant.id, ctx.user, name: "Later")
    {:ok, _tenant} = Releases.set_preview_release(tenant, ready.id, ctx.user)

    view = open(ctx, @pipeline)

    assert has_element?(view, "#replay-pipeline-callout", "Release #{ready.version}: Later")
  end

  test "starts off from the monitor, and a direct send cannot use it", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    view = open(ctx, nil)

    refute has_element?(view, "#replay-release-preview[checked]")

    view |> form("#replay-modal-form", %{"mode" => "direct"}) |> render_change()

    assert has_element?(view, "#replay-release-preview[disabled]")
  end
end
