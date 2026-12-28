defmodule AlterneraWeb.Components.ReplayModalSiteEnvironmentTest do
  @moduledoc """
  Send request for a new request to a reverse site, from a pipeline's page:
  the site its URL names decides the environment, so what the dialog says
  runs, and which of a request's drafts a send reaches, follow the URL.

  async: false: the site is found through the named `:reverse_proxy_vhosts`
  table, which these tests seed, and a `SiteCache.refresh/0` run by another
  test would empty it.
  """

  use AlterneraWeb.ConnCase, async: false

  import Alternera.ReverseProxyTestHelpers,
    only: [create_reverse_site!: 2, update_reverse_site!: 2]

  import Alternera.TestHelpers
  import AlterneraWeb.ReplayHost, only: [open_replay: 4]
  import Phoenix.LiveViewTest

  alias Alternera.DraftTokenFixtures
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Releases
  alias Alternera.Testing.Environment

  setup do
    tenant = create_tenant()
    user = create_user(%{name: "Replay site"})
    create_membership(user, tenant, "tenant_admin")
    line = DraftTokenFixtures.flow!(tenant, "shop · line", :private, [])
    call = DraftTokenFixtures.call(line)
    main = DraftTokenFixtures.flow!(tenant, "shop · POST /orders", "192.0.2.10", [call])
    {:ok, _tenant} = Releases.turn_on(tenant, user)
    {:ok, tenant: tenant, user: user, main: main, middle: line}
  end

  test "a new request to a reverse site speaks of what the site's environment runs", ctx do
    save!(ctx, ctx.middle, %{priority: 60})
    through = %{id: ctx.middle.id, name: ctx.middle.name, revision: 2}
    host = site!(ctx)
    view = open_new(ctx, "https://#{host}/orders", of(ctx.main, %{through: through}))
    assert text(view) =~ "Runs the last saved version of every pipeline"
    refute text(view) =~ "are not released"

    # A host that is no site's.
    type_url(view, "https://other.example.test/orders")
    assert text(view) =~ "Runs what is live."
    assert text(view) =~ "are not released"
  end

  test "a request's draft the site's environment does not reach is said, and not sent", ctx do
    save!(ctx, ctx.main, %{implementation: [DraftTokenFixtures.respond("alone")]})
    request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [ctx.middle])
    DraftTokenFixtures.draft!(request, ctx.user, ctx.middle, %{})
    host = site!(ctx)
    view = open_new(ctx, "https://#{host}/orders", of(ctx.main, %{run_draft: request.id}))

    assert has_element?(view, "option[value='draft:#{request.id}'][selected]")
    assert text(view) =~ "calls none of the pipelines this request drafts"
    view |> element("form[phx-submit]") |> render_submit()
    assert render(view) =~ "reaches none of the request"

    type_url(view, "https://other.example.test/orders")
    assert text(view) =~ "with the draft of line as last saved"
  end

  defp of(main, more), do: Map.merge(%{id: main.id, name: main.name, revision: 1}, more)

  defp text(view) do
    view
    |> element("#replay-pipeline-callout")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp save!(ctx, pipeline, changes) do
    pipeline
    |> Ash.Changeset.for_update(:update, changes)
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    Engine.clear_cache(ctx.tenant.id)
    :sys.get_state(Engine.server_name())
  end

  # A reverse site in the built-in Saved environment; its host.
  defp site!(ctx) do
    host = "site-#{System.unique_integer([:positive])}.example.test"
    site = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: 1)
    {:ok, all} = Environment.by_tenant(ctx.tenant.id, actor: ctx.user, tenant: ctx.tenant.id)
    update_reverse_site!(site, %{environment_id: Enum.find(all, & &1.builtin).id})
    # The cache's own process does not see the test's rows.
    entry = %{site_id: site.id, tenant_id: ctx.tenant.id}
    :ets.insert(:reverse_proxy_vhosts, {host, entry})
    on_exit(fn -> :ets.delete(:reverse_proxy_vhosts, host) end)
    host
  end

  defp open_new(ctx, url, pipeline) do
    request = %{method: "GET", url: url, direction: :reverse}
    open_replay(ctx.tenant, ctx.user, [open_request: request], pipeline: pipeline)
  end

  defp type_url(view, url) do
    view
    |> element("form[phx-submit]")
    |> render_change(%{"_target" => ["url"], "url" => url})
  end
end
