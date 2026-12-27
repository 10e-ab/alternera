defmodule Alternera.Testing.OldPlatformTest do
  @moduledoc """
  A migration compared where its pipeline answers: copies of the reads go to the
  platform behind the site, as if the pipeline were not there, and its answers
  are what the pipeline is compared with (`Testing.OldPlatform`).

  async: false: the copies are recorded by the application's recorder in shared
  sandbox mode, from processes of its own.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]
  import Alternera.TestHelpers

  alias Alternera.H2TestClient
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Testing.MigrationComparison
  alias Alternera.TrafficRepo
  alias Alternera.UUIDv7TestHelper
  alias Ecto.Adapters.SQL.Sandbox

  defmodule Platform do
    @moduledoc false
    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      send(test, {:asked, conn.method, conn.request_path, conn.req_headers})

      case conn.request_path do
        "/orders/expired" -> send_resp(conn, 401, "")
        _path -> conn |> put_resp_content_type("application/json") |> send_resp(200, body())
      end
    end

    defp body, do: ~s({"state":"OLD"})
  end

  setup do
    # The recorder writes through `TrafficRepo`, whose connection in a test is
    # another than the one the comparison reads through. Its rows are committed,
    # so that they are seen there, and deleted afterwards.
    repo = Sandbox.start_owner!(Alternera.Repo, shared: true)
    traffic = Sandbox.start_owner!(TrafficRepo, shared: true, sandbox: false)
    tenant = create_tenant()

    on_exit(fn ->
      TrafficRepo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant.id)
      ])

      Sandbox.stop_owner(traffic)
      Sandbox.stop_owner(repo)
    end)

    actor = MaskingFixtures.member(tenant, "developer", %{name: "Developer"})
    host = "old-#{System.unique_integer([:positive])}.test"
    port = H2TestClient.start_bandit({Platform, self()})
    site = create_reverse_site!(tenant, hostname: host, upstream_port: port)

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "New",
        host_pattern: host,
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{
              "status" => 200,
              "content_type" => "application/json",
              "body" => ~s({"state":"NEW"})
            }
          }
        ]
      })

    ctx = %{tenant: tenant, actor: actor, host: host, site: site, pipeline: pipeline}

    unit =
      MigrationUnit
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Orders", site_ids: [site.id], pipeline_id: pipeline.id},
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.create!()

    change!(ctx, unit, :answer, %{answers: :new})
    change!(ctx, unit, :compare, %{compare: true})
    Map.put(ctx, :unit, unit)
  end

  defp change!(ctx, unit, action, attrs) do
    [site] = Ash.load!(unit, :sites, actor: ctx.actor, tenant: ctx.tenant.id).sites

    site
    |> Ash.Changeset.for_update(action, attrs, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.update!()
  end

  # A request the pipeline answered, unless `attrs` say otherwise.
  defp request(ctx, ago, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -ago, :second)

    base = %{
      tenant_id: ctx.tenant.id,
      reverse_site_id: ctx.site.id,
      direction: :reverse,
      method: "GET",
      url: "http://#{ctx.host}/orders/1",
      status_code: 200,
      request_headers: %{"x-client" => "shop", "traceparent" => "00-of-the-client"},
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_text_body: ~s({"state":"NEW"}),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: at,
      responded_at: at,
      applied_pipeline_ids: [ctx.pipeline.id]
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp run!(ctx) do
    {:ok, unit} = MigrationComparison.run(ctx.unit, actor: ctx.actor, quiet_seconds: 0)
    {:ok, findings} = MigrationComparison.findings(unit, ctx.actor)
    [site] = unit.sites
    {site, findings, MigrationComparison.counts(site, findings)}
  end

  test "asks the platform behind the site, once for each read, and never for a write", ctx do
    read = request(ctx, 100)
    request(ctx, 200, %{method: "POST"})

    # The stand-in's own headers differ too.
    assert {site, findings, %{different: 1, same: 0, not_compared: 0}} = run!(ctx)
    assert %{where: "answer"} = finding = Enum.find(findings, &(&1.name == "$.state"))

    assert_received {:asked, "GET", "/orders/1", headers}
    assert {"x-client", "shop"} in headers
    refute {"traceparent", "00-of-the-client"} in headers
    refute_received {:asked, _method, _path, _headers}

    # What is compared is the copy, which is no request of a client's.
    assert [copy_id] = site.compared_ids
    copy = Ash.get!(HttpExchange, copy_id, authorize?: false, tenant: ctx.tenant.id)
    assert copy.parent_exchange_id == read.id
    assert copy.applied_pipeline_ids == []
    assert copy.upstream == "called"

    assert {:ok, examples} = MigrationComparison.examples(ctx.unit, [finding], ctx.actor)
    assert %{old: ~s("OLD"), new: ~s("NEW")} = examples[finding.id]

    assert {%{compared_ids: [^copy_id]}, _findings, _counts} = run!(ctx)
    refute_received {:asked, _method, _path, _headers}
  end

  test "a host that the client wrote in capitals is still the site's", ctx do
    host = String.upcase(ctx.host)
    request(ctx, 100, %{url: "http://#{host}/orders/1", request_headers: %{"host" => host}})

    assert {_site, _findings, %{different: 1, not_compared: 0}} = run!(ctx)
    assert_received {:asked, "GET", "/orders/1", _headers}
  end

  test "a read from before the switch is compared as it is", ctx do
    before =
      request(ctx, 100, %{applied_pipeline_ids: [], response_text_body: ~s({"state":"OLD"})})

    assert {%{compared_ids: [id]}, [_finding], %{different: 1}} = run!(ctx)
    assert id == before.id
    refute_received {:asked, _method, _path, _headers}
  end

  test "says why the platform could not be asked", ctx do
    request(ctx, 100, %{url: "http://#{ctx.host}/orders/expired"})
    request(ctx, 200, %{request_headers: %{"authorization" => "[REDACTED]"}})
    request(ctx, 300, %{url: "http://elsewhere.test/orders/1"})

    assert {_site, findings, %{not_compared: 3, different: 0}} = run!(ctx)

    assert Enum.sort(Enum.map(findings, & &1.key)) ==
             ~w(copy|masked copy|other_site copy|refused_sign_in)

    assert Enum.all?(findings, &(&1.where == "copy" and &1.outcome == :not_compared))
    assert_received {:asked, "GET", "/orders/expired", _headers}
    refute_received {:asked, _method, _path, _headers}
  end

  test "a URL with a stray percent sign stops nothing, and a mask in it is still seen", ctx do
    request(ctx, 100, %{url: "http://#{ctx.host}/orders/1?discount=5%zz"})
    request(ctx, 200, %{url: "http://#{ctx.host}/orders/1?discount=5%zz&key=%5BREDACTED%5D"})

    assert {_site, findings, %{not_compared: 1, different: 1}} = run!(ctx)
    assert Enum.any?(findings, &(&1.key == "copy|masked"))
    assert_received {:asked, "GET", "/orders/1", _headers}
    refute_received {:asked, _method, _path, _headers}
  end

  test "back on the old platform, what the pipeline answered is left out", ctx do
    request(ctx, 100)
    change!(ctx, ctx.unit, :answer, %{answers: :old})
    assert {%{compared_ids: []}, [], _counts} = run!(ctx)
    refute_received {:asked, _method, _path, _headers}
  end
end
