defmodule AlterneraWeb.Integration.ReplayPipelineRunTest do
  @moduledoc """
  The Replay dialog from a pipeline's page, end to end against both doors: a
  reverse site's exchange is sent, the run is found, the dialog says so, and
  the replay's exchange is marked with the one it repeats.
  """

  # async: false — starts both doors (their ports are global).
  use AlterneraWeb.ConnCase, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.DraftTokenFixtures
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Repo
  alias AlterneraWeb.Components.ReplayModal

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  defmodule HostLive do
    @moduledoc false
    use AlterneraWeb, :live_view

    @impl true
    def mount(_params, session, socket) do
      {:ok, assign(socket, Map.new(session, fn {key, value} -> {String.to_atom(key), value} end))}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={ReplayModal}
        id="replay-modal"
        tenant_id={@tenant_id}
        current_user={@user}
        pipeline={@pipeline}
        open_exchange={assigns[:exchange_id]}
        open_copy={assigns[:open_copy]}
        open_request={assigns[:open_request]}
      />
      """
    end
  end

  setup do
    %{port: _forward_port} = start_forward_proxy!()
    start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("replay-run")
    create_reverse_site!(tenant, hostname: host, answer_only: true)
    refresh_site_cache()

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "replay-run: respond",
        host_pattern: host,
        enabled: true,
        priority: 10,
        on_receive: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
          }
        ]
      })

    user = create_user(%{name: "Replay run"})
    create_membership(user, tenant, "tenant_admin")

    source =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "http://#{host}/parts/1",
        status_code: 200,
        direction: :reverse,
        request_headers: %{"host" => host},
        response_headers: %{},
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    ctx = %{tenant: tenant, user: user, pipeline: pipeline}
    view = host(ctx, %{"exchange_id" => source.id})

    {:ok, Map.merge(ctx, %{view: view, source: source, host: host})}
  end

  defp host(ctx, opening) do
    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session:
          Map.merge(opening, %{
            "tenant_id" => ctx.tenant.id,
            "user" => ctx.user,
            "pipeline" => %{
              id: to_string(ctx.pipeline.id),
              name: ctx.pipeline.name,
              revision: ctx.pipeline.revision
            }
          })
      )

    view
  end

  defp replay_of(tenant, id) do
    %{rows: [[marked]]} =
      Repo.query!(
        "SELECT metadata->>'replay_of' FROM http_exchanges WHERE tenant_id = $1 AND id = $2",
        [Ecto.UUID.dump!(tenant.id), id]
      )

    marked
  end

  # The exchange buffer writes through `TrafficRepo`, whose sandbox transaction
  # `Repo`'s does not see (in production they are one database), so a row in
  # `Repo` takes its trace and its execution, for the read that follows them.
  defp send_replay(view, tenant, source) do
    view |> form("#replay-modal-form") |> render_submit()

    id = execution_exchange(tenant, 100)
    trace_id = view |> trace_id() |> Ecto.UUID.dump!()

    tenant_id = Ecto.UUID.dump!(tenant.id)
    copy = tenant |> copy_of(source) |> Map.fetch!(:id) |> Ecto.UUID.dump!()

    Repo.query!(
      "UPDATE http_exchanges SET trace_id = $1, metadata = '{}' WHERE tenant_id = $2 AND id = $3",
      [trace_id, tenant_id, copy]
    )

    Repo.query!(
      "UPDATE pipeline_executions SET exchange_id = $1 WHERE tenant_id = $2 AND exchange_id = $3",
      [copy, tenant_id, id]
    )

    render_async(view, 10_000)
    render_async(view, 10_000)
    copy
  end

  defp execution_exchange(tenant, tries) do
    case Repo.query!(
           "SELECT exchange_id FROM pipeline_executions WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant.id)]
         ).rows do
      [[id]] ->
        id

      [] when tries > 0 ->
        Process.sleep(20)
        execution_exchange(tenant, tries - 1)
    end
  end

  defp trace_id(view) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, "replay-modal", assigns, _private, _prints}} -> assigns.trace_id
      _other -> nil
    end)
  end

  defp copy_of(tenant, source) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: source.method,
      url: source.url,
      status_code: 200,
      request_headers: %{},
      response_headers: %{},
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "the run is found, shown and marked", %{view: view, tenant: tenant, source: source} do
    replayed = send_replay(view, tenant, source)

    assert has_element?(view, "#replay-run-ran", "Pipeline")
    assert has_element?(view, "#replay-run-show")

    assert replay_of(tenant, replayed) == source.id
  end

  test "from the stored copy the run is found, and marked with the exchange it is of", ctx do
    gone = %{id: Uniq.UUID.uuid7(), method: "GET", url: ctx.source.url}

    copy =
      ExchangeSnapshot.build_for_pipeline(
        Map.merge(gone, %{
          request_headers: %{"host" => ctx.host, "authorization" => "[REDACTED]"},
          requested_at: DateTime.utc_now()
        })
      )

    Repo.query!(
      "UPDATE pipelines SET source_exchange_id = $1, linked_exchange_snapshot = $2, " <>
        "linked_exchange_snapshot_at = now() WHERE id = $3",
      [Ecto.UUID.dump!(gone.id), copy, Ecto.UUID.dump!(ctx.pipeline.id)]
    )

    view =
      host(ctx, %{
        "open_copy" => %{
          pipeline_id: to_string(ctx.pipeline.id),
          exchange_id: gone.id,
          direction: :reverse
        }
      })

    replayed = send_replay(view, ctx.tenant, gone)

    assert has_element?(view, "#replay-run-ran", "Pipeline")
    assert replay_of(ctx.tenant, replayed) == gone.id
  end

  test "from the monitor a draft's exchange runs the draft again, and Live when picked", ctx do
    request = DraftTokenFixtures.request!(ctx.tenant, ctx.user, [ctx.pipeline])
    answer = [DraftTokenFixtures.respond("from the draft")]
    DraftTokenFixtures.draft!(request, ctx.user, ctx.pipeline, %{implementation: answer})

    fact = %{
      "draft" => %{"ran" => "draft", "request_id" => request.id, "reference" => "456789ab"}
    }

    Repo.query!("UPDATE http_exchanges SET metadata = $1 WHERE id = $2", [
      fact,
      Ecto.UUID.dump!(ctx.source.id)
    ])

    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session: %{
          "tenant_id" => ctx.tenant.id,
          "user" => ctx.user,
          "pipeline" => nil,
          "exchange_id" => ctx.source.id
        }
      )

    form = element(view, "#replay-modal-form")
    render_submit(form)
    html = render_async(view, 10_000)
    assert html =~ "from the draft"
    assert html =~ "ran the draft"

    render_change(form, %{"_target" => ["run"], "run" => "live"})
    render_submit(form)
    html = render_async(view, 10_000)
    assert html =~ "answered"
    refute html =~ "from the draft"
  end

  test "a new request finds its run, and carries no mark", ctx do
    # The test site listens on cleartext only; a real one takes the https default.
    url = "http://#{ctx.host}/parts/new"

    view =
      host(ctx, %{"open_request" => %{method: "GET", url: url, direction: :reverse}})

    replayed = send_replay(view, ctx.tenant, %{method: "GET", url: url})

    assert has_element?(view, "#replay-run-ran", "Pipeline")
    assert replay_of(ctx.tenant, replayed) == nil
  end
end
