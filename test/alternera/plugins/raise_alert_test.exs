defmodule Alternera.Plugins.RaiseAlertTest do
  @moduledoc """
  The step "Raise an alert" (plan 072 phase 6): it raises an alert about
  its pipeline and what the exchange calls, plus the systems it adds and
  less what it leaves out, raising the open one again on the next run,
  ends it with `action: end`, and passes without failing the request when
  a system it names does not exist.
  """

  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  import Alternera.TestHelpers

  alias Alternera.Alerts.Book
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.RaiseAlert

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/orders",
    path: "/orders",
    headers: %{},
    id: "exch-1"
  }

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{tenant: tenant, admin: admin, erp: erp}
  end

  defp run(tenant_id, settings, request \\ @request) do
    sections = %{
      before: [%{"id" => "alert", "plugin" => "raise_alert", "settings" => settings}],
      implementation: [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "ok", "content_type" => "text/plain"}
        }
      ],
      continue: false
    }

    pipeline =
      %{id: "p", name: "orders-to-erp", tenant_id: tenant_id, priority: 100}
      |> Map.merge(
        Runner.prepare(sections, %{
          tenant_id: tenant_id,
          pipeline_id: "p",
          pipeline_name: "orders-to-erp"
        })
      )

    {request, one, _continue?} = Runner.cascade_step(pipeline, request)
    {request, _applied} = Runner.finish_cascade(request, [one])
    request.pipeline_result
  end

  test "settings add and leave out things, and a Configuration step may fill the sentence" do
    assert {:ok, %{also_about: ["erp", "crm"], leave_out: [], action: "raise"}} =
             RaiseAlert.init(%{"also_about" => "erp, crm", "title" => "Down"})

    assert {:ok, %{also_about: []}} = RaiseAlert.init(%{"title" => "Down"})
    # Nothing but the sentence is needed: the alert finds what it is about.
    assert PluginTest.configured?(RaiseAlert, %{"title" => "Down"})

    assert {:error, _} = RaiseAlert.init(%{"title" => "Down", "action" => "maybe"})
  end

  test "the alert is about the pipeline and what it calls; raised again, then ended", ctx do
    settings = %{
      "title" => "Orders are not reaching the ERP",
      "summary" => "Order failed",
      "closes_when" => "When an order goes through"
    }

    run(ctx.tenant.id, settings)
    run(ctx.tenant.id, settings)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.raised_by_kind == :pipeline
    assert alert.raised_by == "orders-to-erp"
    assert alert.closes_when == "When an order goes through"

    # The exchange goes to "h", a host no system has.
    assert [%{"kind" => "pipeline", "ref" => "p"}, %{"kind" => "host", "ref" => "h"}] =
             alert.about

    {:ok, alert} = Book.get(ctx.tenant.id, ctx.admin, alert.id)
    assert Enum.map(alert.events, & &1.kind) == [:raised, :told, :again]

    run(ctx.tenant.id, Map.put(settings, "action", "end"))
    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.state == :over
    assert alert.ended_how =~ "orders-to-erp"
  end

  test "a simulation's exchange raises none", ctx do
    simulated = %Alternera.Proxy.Simulated{run_id: Ecto.UUID.generate(), row: "s"}
    request = Map.put(@request, :auth_info, %{simulation: simulated})
    assert %{} = run(ctx.tenant.id, %{"title" => "Down"}, request)
    assert Book.list(ctx.tenant.id, ctx.admin) == {:ok, []}
  end

  test "kept and lost go on the alert, raised again replace them, and an end sets them", ctx do
    settings = %{"title" => "Orders wait", "kept" => "23 orders", "lost" => "Nothing"}
    run(ctx.tenant.id, settings)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.data == %{"kept" => "23 orders", "lost" => "Nothing"}

    run(ctx.tenant.id, Map.put(settings, "kept", "24 orders"))
    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.data["kept"] == "24 orders"

    # A blank figure is not set; an end step without figures leaves them.
    run(ctx.tenant.id, %{"title" => "Orders wait", "kept" => " "})
    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.data["kept"] == "24 orders"

    run(ctx.tenant.id, %{"title" => "Orders wait", "action" => "end", "kept" => "0 orders"})
    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.state == :over
    assert alert.data == %{"kept" => "0 orders", "lost" => "Nothing"}
  end

  test "the step adds a system and leaves out the host", ctx do
    run(ctx.tenant.id, %{"title" => "Down", "also_about" => "erp", "leave_out" => "h"})

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    erp = ctx.erp.id

    assert [%{"kind" => "pipeline"}, %{"kind" => "system", "ref" => ^erp, "name" => "ERP"}] =
             alert.about

    refute Enum.any?(alert.about, &Map.has_key?(&1, "key"))
  end

  test "an unknown system is logged and the alert is about the rest", ctx do
    # The test log level is `:none`: let this module's errors through.
    Logger.put_module_level(RaiseAlert, :error)
    on_exit(fn -> Logger.delete_module_level(RaiseAlert) end)

    log =
      capture_log([level: :error], fn ->
        result = run(ctx.tenant.id, %{"also_about" => "nope", "title" => "Down"})
        assert %{error: nil, status: :respond} = result
      end)

    assert log =~ "Raise an alert"
    assert {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    refute Enum.any?(alert.about, &(&1["kind"] == "system"))
  end

  test "a tenant with Alerts off gets none, and the step passes", ctx do
    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :alerts, false, ctx.admin)
    run(ctx.tenant.id, %{"summary" => "Orders fail"})
    assert {:ok, []} = Book.list(ctx.tenant.id, ctx.admin)
  end
end
