defmodule Alternera.Testing.MigrationComparisonTest do
  @moduledoc """
  `Testing.MigrationComparison`: which requests a migration's comparison takes,
  what it keeps of the findings, and how they count once decided. How flows
  compare is `FlowRunTest`'s.
  """
  use Alternera.DataCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]
  import Alternera.TestHelpers, only: [create_client: 2, create_tenant: 0]

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Repo
  alias Alternera.Testing.MigrationComparison
  alias Alternera.UUIDv7TestHelper

  setup do
    tenant = create_tenant()
    host = "old-#{System.unique_integer([:positive])}.example.com"

    ctx = %{
      tenant: tenant,
      host: host,
      site: create_reverse_site!(tenant, hostname: host, upstream_port: 9),
      actor: MaskingFixtures.member(tenant, "developer", %{name: "Developer"}),
      pipeline:
        insert_pipeline(%{tenant_id: tenant.id, name: "New", implementation: answer("NEW")})
    }

    unit =
      MigrationUnit
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Orders",
          site_ids: [ctx.site.id],
          pipeline_id: ctx.pipeline.id,
          conditions: [%{"type" => "path", "operator" => "starts_with", "value" => "/orders"}]
        },
        actor: ctx.actor,
        tenant: tenant.id
      )
      |> Ash.create!()

    compare!(ctx, unit, true)
    Map.put(ctx, :unit, unit)
  end

  defp compare!(ctx, unit, on?) do
    for site <- Ash.load!(unit, :sites, actor: ctx.actor, tenant: ctx.tenant.id).sites do
      site
      |> Ash.Changeset.for_update(:compare, %{compare: on?},
        actor: ctx.actor,
        tenant: ctx.tenant.id
      )
      |> Ash.update!()
    end
  end

  defp answer(state, status \\ 200) do
    [
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{
          "status" => status,
          "content_type" => "application/json",
          "body" => ~s({"state":"#{state}"})
        }
      }
    ]
  end

  defp request(ctx, ago, body, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -ago, :second)

    base = %{
      tenant_id: ctx.tenant.id,
      reverse_site_id: ctx.site.id,
      correlation_id: "order-#{ago}",
      direction: :reverse,
      method: "GET",
      url: "https://#{ctx.host}/orders/1",
      status_code: 200,
      request_headers: %{},
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_text_body: Jason.encode!(body),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: at,
      responded_at: at
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp run!(ctx, opts \\ []) do
    {:ok, unit} = MigrationComparison.run(ctx.unit, [{:actor, ctx.actor} | opts])
    {:ok, findings} = MigrationComparison.findings(unit, ctx.actor)
    [site] = unit.sites
    {site, findings, MigrationComparison.counts(site, findings)}
  end

  defp decide!(ctx, finding, status) do
    finding
    |> Ash.Changeset.for_update(:decide, %{status: status},
      actor: ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()
  end

  defp rewrite!(ctx, state), do: implement!(ctx, answer(state))

  defp implement!(ctx, implementation) do
    Pipeline
    |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    |> Ash.Changeset.for_update(:update, %{implementation: implementation}, authorize?: false)
    |> Ash.update!()
  end

  test "what this app answered itself is not the old platform's answer", ctx do
    refused = %{upstream: "not_called", termination: :proxy_refused, status_code: 401}
    request(ctx, 100, %{}, refused)
    request(ctx, 200, %{}, %{upstream: "failed", termination: :proxy_error, status_code: 502})
    called = request(ctx, 300, %{state: "OLD"}, %{upstream: "called"})

    {site, _findings, _counts} = run!(ctx)
    assert site.compared_ids == [called.id]
  end

  test "a site that is not compared this time keeps what it had", ctx do
    host = "second-#{ctx.host}"
    second = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: 9)

    # A named environment counts only with its licence, which this does without.
    Repo.query!(
      "INSERT INTO migration_sites (id, tenant_id, unit_id, reverse_site_id, inserted_at, updated_at) " <>
        "VALUES (gen_random_uuid(), $1, $2, $3, now(), now())",
      Enum.map([ctx.tenant.id, ctx.unit.id, second.id], &Ecto.UUID.dump!/1)
    )

    first_request = request(ctx, 100, %{state: "OLD"})
    there = %{reverse_site_id: second.id, url: "https://#{host}/orders/1"}
    request(ctx, 200, %{state: "OLD"}, there)
    run = fn -> MigrationComparison.run(ctx.unit, actor: ctx.actor) end
    site = fn unit, id -> Enum.find(unit.sites, &(&1.reverse_site_id == id)) end

    # The first is compared, then only the second.
    {:ok, unit} = run.()
    compare!(ctx, unit, true)

    unit
    |> site.(ctx.site.id)
    |> Ash.Changeset.for_update(:compare, %{compare: false},
      actor: ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()

    {:ok, unit} = run.()
    {:ok, [finding]} = MigrationComparison.findings(unit, ctx.actor)
    assert first_request.id in finding.exchange_ids and length(finding.exchange_ids) == 2

    for id <- [ctx.site.id, second.id] do
      assert %{different: 1, same: 0} = MigrationComparison.counts(site.(unit, id), [finding])
    end
  end

  test "takes the site's requests that belong to the unit, and counts what differs", ctx do
    same = request(ctx, 100, %{state: "NEW"})
    old = request(ctx, 200, %{state: "OLD"})
    request(ctx, 300, %{state: "OLD"}, %{url: "https://#{ctx.host}/other"})
    request(ctx, 400, %{state: "OLD"}, %{reverse_site_id: nil})

    {site, [finding], counts} = run!(ctx)
    assert Enum.sort(site.compared_ids) == Enum.sort([same.id, old.id])
    assert site.compared_at
    assert counts == %{same: 1, different: 1, decided: 0, failing: 0, not_compared: 0}
    assert %{status: :open, where: "answer", part: "Body", name: "$.state"} = finding
    assert finding.exchange_ids == [old.id]
    refute same.id in finding.exchange_ids

    # The values are not stored; an example is run for whoever asks.
    assert {:ok, examples} = MigrationComparison.examples(ctx.unit, [finding], ctx.actor)
    assert %{old: ~s("OLD"), new: ~s("NEW")} = examples[finding.id]
  end

  test "an example masks a call's parameter for an administrator too, and none is stored", ctx do
    tenant = Ash.update!(ctx.tenant, %{mask_query_params: ["subscription"]}, authorize?: false)
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    address = "https://crm.example.com/customers?subscription="
    client = create_client(tenant, %{pipelines_may_act_as: true})

    call = %{
      "id" => "customer",
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => address <> "new-key",
        "as_client_id" => client.id,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]
      }
    }

    Pipeline
    |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: tenant.id)
    |> Ash.Changeset.for_update(:update, %{implementation: [call | answer("NEW")]},
      authorize?: false
    )
    |> Ash.update!()

    request(ctx, 100, %{state: "NEW"})

    request(ctx, 99, %{}, %{
      correlation_id: "order-100",
      direction: :forward,
      reverse_site_id: nil,
      url: address <> "old-key"
    })

    {_site, [finding], _counts} = run!(ctx)
    assert %{part: "Query", name: "subscription"} = finding
    refute inspect(Map.from_struct(finding), limit: :infinity) =~ ~r/old-key|new-key/

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    assert {:ok, examples} = MigrationComparison.examples(ctx.unit, [finding], admin)
    mask = Alternera.DataMasker.mask_value()
    assert %{old: ^mask, new: ^mask} = examples[finding.id]
  end

  test "a decision stays through the next comparison, and its requests count as decided", ctx do
    request(ctx, 100, %{state: "OLD"})
    {_site, [finding], %{different: 1}} = run!(ctx)

    decided = decide!(ctx, finding, :accepted)
    assert decided.decided_by_name == "Developer"

    assert {_site, [%{status: :accepted}], %{same: 0, different: 0, decided: 1}} = run!(ctx)
    assert %{status: :open} = decide!(ctx, decided, :open)
  end

  test "a worse status is a failure, and accepting one does not cover another", ctx do
    first = request(ctx, 100, %{state: "NEW"})
    implement!(ctx, answer("NEW", 502))
    {_site, [finding], %{different: 1, failing: 1}} = run!(ctx)
    assert %{part: "Status", name: "200 → 502", outcome: :failed} = finding

    decide!(ctx, finding, :accepted)
    assert {_site, [_accepted], %{different: 0, decided: 1, failing: 1}} = run!(ctx)

    implement!(ctx, answer("NEW", 400))
    {_site, findings, %{different: 1}} = run!(ctx)
    assert %{status: :open, exchange_ids: [id]} = Enum.find(findings, &(&1.name == "200 → 400"))
    assert id == first.id

    # A better one is a difference like any other.
    request(ctx, 50, %{}, %{status_code: 500})
    implement!(ctx, answer("NEW"))
    {_site, findings, _counts} = run!(ctx)
    assert %{outcome: :different} = Enum.find(findings, &(&1.name == "500 → 200"))
  end

  test "failures come first, then what the client gets", ctx do
    for ago <- [100, 200], do: request(ctx, ago, %{state: "OLD"})
    request(ctx, 300, %{state: "NEW"}, %{status_code: 201})
    request(ctx, 400, %{state: "NEW"}, %{status_code: 500})
    implement!(ctx, answer("NEW"))
    {_site, findings, _counts} = run!(ctx)
    assert List.first(findings).name == "$.state"

    implement!(ctx, answer("NEW", 404))
    {_site, findings, _counts} = run!(ctx)
    outcomes = for %{status: :open, outcome: outcome} <- findings, do: outcome
    assert outcomes == Enum.sort_by(outcomes, &(&1 != :failed))
    assert List.first(outcomes) == :failed
  end

  test "a request without recorded backend calls is not compared with a pipeline that calls",
       ctx do
    request(ctx, 100, %{state: "OLD"})
    client = create_client(ctx.tenant, %{pipelines_may_act_as: true})

    implement!(ctx, [
      %{
        "id" => "stock",
        "plugin" => "request",
        "settings" => %{
          "method" => "GET",
          "url" => "https://stock.example.com/items",
          "as_client_id" => client.id,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "stock"}}]
        }
      }
      | answer("NEW")
    ])

    {_site, [finding], counts} = run!(ctx)
    assert %{where: "recording", outcome: :not_compared} = finding
    assert %{same: 0, different: 0, not_compared: 1} = counts

    # With a recorded call, one the pipeline should not make is its difference.
    request(ctx, 99, %{}, %{
      correlation_id: "order-100",
      direction: :forward,
      reverse_site_id: nil,
      url: "https://prices.example.com/items"
    })

    {_site, findings, %{different: 1, not_compared: 0}} = run!(ctx)
    assert Enum.any?(findings, &(&1.where == "step" and &1.outcome == :failed))
  end

  test "what the pipeline no longer does is fixed, and open again when it is back", ctx do
    request(ctx, 100, %{state: "OLD"})
    {_site, [%{status: :open}], _counts} = run!(ctx)

    rewrite!(ctx, "OLD")
    assert {_site, [%{status: :fixed}], %{same: 1, different: 0}} = run!(ctx)

    rewrite!(ctx, "NEW")
    assert {_site, [%{status: :open}], %{different: 1}} = run!(ctx)
  end

  test "a rare difference is not fixed because the newest requests do not have it", ctx do
    rare = request(ctx, 500, %{state: "NEW", note: "hello"})
    {_site, [%{name: "$.note"}], _counts} = run!(ctx)

    request(ctx, 100, %{state: "NEW"})
    {site, [finding], _counts} = run!(ctx, limit: 1)
    assert finding.status == :open
    assert finding.exchange_ids == [rare.id]
    assert length(site.compared_ids) == 2

    # Nor when its request is no longer stored to be asked.
    Repo.query!("DELETE FROM http_exchanges WHERE id = $1", [Ecto.UUID.dump!(rare.id)])
    assert {_site, [%{status: :open}], %{same: 1, different: 0, not_compared: 0}} = run!(ctx)
  end

  test "who and what is refused", ctx do
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Viewer"})
    assert {:error, :not_allowed} = MigrationComparison.run(ctx.unit, actor: viewer)

    compare!(ctx, ctx.unit, false)
    assert {:error, :not_comparing} = MigrationComparison.run(ctx.unit, actor: ctx.actor)
  end
end
