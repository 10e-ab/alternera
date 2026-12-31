defmodule Alternera.Alerts.RecentCallsTest do
  @moduledoc """
  The calls an alert's page shows (`Alerts.RecentCalls`): per minute over
  the hour, refused ones apart; the flows; the refused since the alert
  opened; the last refused call; and a port another system owns left out.
  """

  use Alternera.DataCase, async: true

  import Alternera.ListFixtures

  alias Alternera.Alerts.RecentCalls
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    {:ok, admin_port} =
      Systems.create(tenant.id, admin, %{key: "erp-admin", name: "ERP admin"}, [
        %{host_pattern: "api.erp.example:8443"}
      ])

    {:ok, tenant: tenant, admin: admin, erp: erp, admin_port: admin_port}
  end

  defp read(ctx, opened_at, ended_at \\ nil, scope \\ :unmasked) do
    {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
    RecentCalls.read(ctx.tenant.id, matcher, ctx.erp.id, opened_at, ended_at, scope)
  end

  test "counts the hour per minute, the flows, and the last refused call", ctx do
    opened_at = DateTime.add(DateTime.utc_now(), -1, :second)
    flow = Ecto.UUID.generate()

    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/salesorders",
      status_code: 200,
      applied_pipeline_ids: [flow]
    })

    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/a", status_code: 404})
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/b", status_code: nil})

    last =
      create_http_exchange(ctx.tenant, %{
        method: "POST",
        url: "https://api.erp.example/salesorders?token=secret",
        status_code: 503,
        response_time_us: 31_000,
        applied_pipeline_ids: [flow],
        response_storage_type: :inline_text,
        response_text_body: ~s({ "error": "backend not available" })
      })

    # A simulation's call opened no alert, so it is not counted.
    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/simulated",
      status_code: 503,
      simulation_run_id: Ecto.UUID.generate()
    })

    # Another system's port, and another host: neither is counted.
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example:8443/x", status_code: 500})
    create_http_exchange(ctx.tenant, %{url: "https://elsewhere.example/", status_code: 500})

    assert {:ok, recent} = read(ctx, opened_at)

    assert length(recent.minutes) == RecentCalls.minutes()
    assert recent.calls == 4
    assert recent.refused == 2
    assert recent.refused_since == 2
    assert recent.whole_alert?
    assert recent.hosts == ["api.erp.example"]

    assert %{calls: 2, refused: 1} = Enum.find(recent.flows, &(&1.pipeline_id == flow))
    assert %{calls: 2, refused: 1} = Enum.find(recent.flows, &is_nil(&1.pipeline_id))

    assert %{
             id: id,
             method: "POST",
             url: "https://api.erp.example/salesorders",
             status: 503,
             time_ms: 31,
             body: ~s({ "error": "backend not available" })
           } = recent.last_refused

    assert id == last.id
  end

  test "the last answer is masked whole, then cut", ctx do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{mask_body_patterns: [~s("password":"[^"]*")]})
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # The value starts before the cut and ends after it.
    body = String.duplicate("x", 280) <> ~s("password":"S3cret-that-is-long-enough")

    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/a",
      status_code: 503,
      response_storage_type: :inline_text,
      response_text_body: body
    })

    opened_at = DateTime.add(DateTime.utc_now(), -1, :minute)

    assert {:ok, %{last_refused: %{body: masked}}} = read(ctx, opened_at, nil, tenant.id)
    refute masked =~ "S3c"
    assert masked =~ "***"

    assert {:ok, %{last_refused: %{body: stored}}} = read(ctx, opened_at)
    assert stored == String.slice(body, 0, 300)
  end

  test "counts the refused since the alert opened, and reads nothing for a quiet system",
       ctx do
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/early", status_code: 503})
    Process.sleep(5)
    opened_at = DateTime.utc_now()
    Process.sleep(5)
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/late", status_code: 503})

    assert {:ok, recent} = read(ctx, opened_at)
    assert recent.refused == 2
    assert recent.refused_since == 1
    assert recent.last_refused.url == "https://api.erp.example/late"

    {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)

    assert {:ok, quiet} =
             RecentCalls.read(
               ctx.tenant.id,
               matcher,
               Ecto.UUID.generate(),
               opened_at,
               nil,
               :unmasked
             )

    assert quiet.calls == 0
    assert quiet.hosts == []
    assert quiet.last_refused == nil
    assert length(quiet.minutes) == RecentCalls.minutes()
  end

  test "an alert that ended is read over the hour before it ended", ctx do
    ended_at = DateTime.add(DateTime.utc_now(), -2, :hour)
    opened_at = DateTime.add(ended_at, -30 * 60, :second)
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/now", status_code: 503})

    assert {:ok, recent} = read(ctx, opened_at, ended_at)
    assert recent.calls == 0
    assert recent.last_refused == nil
    assert DateTime.compare(recent.to, ended_at) == :eq
  end
end
