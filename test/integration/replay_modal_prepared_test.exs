defmodule Alternera.Integration.ReplayModalPreparedTest do
  @moduledoc """
  Replay's Prepared by a pipeline sent through a reverse site, in this app: a
  secret the pipeline wrote reaches the upstream as its value, and what
  Replay keeps and what is recorded name the reference.
  """

  # async: false — shared reverse listeners and named site caches.
  use AlterneraWeb.ConnCase, async: false

  import Alternera.ReverseProxyTestHelpers
  import Alternera.TenantVarFixtures, only: [create_variable: 4]
  import Alternera.TestHelpers, only: [assert_eventually: 1]
  import AlterneraWeb.ReplaySimulatorHost, except: [render: 1]
  import Phoenix.LiveViewTest, except: [open: 2]

  alias Alternera.MaskingFixtures
  alias Alternera.TrafficRepo

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  test "a secret goes to the upstream and stays a reference here" do
    start_reverse_listeners!()
    tenant = create_reverse_tenant!() |> switch(:simulator, true)
    upstream = start_upstream!(body: "upstream-ok")
    host = unique_hostname("replayed")
    site = create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
    create_variable(tenant.id, "KEY", "s3cr3t-value", secret: true)
    pipeline = private_pipeline(tenant, [set_header("X-Partner-Key", "Bearer {{secret.KEY}}")])

    exchange =
      exchange(tenant, %{
        direction: :reverse,
        reverse_site_id: site.id,
        method: "GET",
        url: "http://#{host}/orders",
        request_headers: %{"Host" => host},
        request_text_body: nil,
        request_storage_type: nil
      })

    view =
      %{tenant: tenant, user: MaskingFixtures.member(tenant, "tenant_admin")}
      |> host()
      |> open(%{"open_exchange" => exchange.id})
      |> prepare_by(pipeline)
      |> previewed()

    view |> form("#replay-modal-form") |> render_submit()
    sent(view)

    assert %{status: 200, body: "upstream-ok"} = modal(view).response
    assert [request] = upstream_requests(upstream)
    assert inspect(request, limit: :infinity, printable_limit: :infinity) =~ "Bearer s3cr3t-value"
    assert {"X-Partner-Key", "Bearer {{secret.KEY}}"} in modal(view).sent_request.headers

    assert_eventually(fn ->
      %{rows: rows} =
        TrafficRepo.query!(
          "SELECT request_headers::text FROM http_exchanges WHERE tenant_id = $1 AND id <> $2",
          [Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(exchange.id)]
        )

      assert [[headers]] = rows
      assert headers =~ "secret.KEY"
      refute headers =~ "s3cr3t-value"
    end)
  end
end
