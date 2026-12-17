defmodule Alternera.Plugins.ScriptResourcesTest do
  @moduledoc """
  Lua's `resources.get` (spec 069, T052) against the proxy's host and the
  finance package's records: a hit as a table, a miss as nil, another
  failure as `resource_error`, and the licence. Not async: the script runs
  in a sandbox worker, which reads the database through the shared
  sandbox connection.
  """
  # async: false — the script's sandbox worker shares the test's connection.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Licensing
  alias Alternera.Plugins.PluginHost
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias Alternera.ScriptStep

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    {:ok, _} =
      Records.create(Registry.get("finance.vat_code"), %{tenant_id: tenant.id, actor: admin}, %{
        code: "SE25",
        rate: "25",
        country_code: "SE"
      })

    %{tenant: tenant.id}
  end

  defp run(tenant, source, extra \\ %{}) do
    {:ok, opts} =
      ScriptStep.init(%{"direction" => "response", "language" => "lua", "source" => source})

    context = %{
      tenant_id: tenant,
      pipeline_id: "00000000-0000-0000-0000-000000000001",
      pipeline_name: "script",
      step: 1,
      phase: :response_body,
      content_type: "application/json"
    }

    context = Map.merge(context, extra)

    {result, _log} = with_log(fn -> ScriptStep.run("{}", opts, context, []) end)
    result
  end

  test "a reference is the code of the record it names", %{tenant: t} do
    ctx = %{tenant_id: t, actor: %{system: true}}
    units = Registry.get("finance.unit_of_measure")
    {:ok, _} = Records.create(units, ctx, %{code: "G", name: "Gram"})

    {:ok, _} =
      Records.create(units, ctx, %{
        code: "KG",
        name: "Kilogram",
        base_unit_code: "G",
        factor: 1000
      })

    assert {:ok, "G nil", _summary} =
             run(
               t,
               ~s|local u = resources.get("finance.unit_of_measure", "KG") return u.base_unit_code .. " " .. tostring(u.base_unit_id)|
             )
  end

  test "a hit is a table of the record", %{tenant: t} do
    assert {:ok, "SE25 SE", _summary} =
             run(
               t,
               ~s|local v = resources.get("finance.vat_code", "SE25") return v.code .. " " .. v.country_code|
             )
  end

  test "a miss is nil", %{tenant: t} do
    assert {:ok, "nil", _summary} =
             run(t, ~s|return tostring(resources.get("finance.vat_code", "NOPE"))|)
  end

  test "an unknown resource fails the step with resource_error", %{tenant: t} do
    assert {:error, "resource_error", message} =
             run(t, ~s|return resources.get("finance.vat_cod", "SE25")|)

    assert message =~ "no resource finance.vat_cod"
  end

  # The name is the script's text and reaches the log on a failure: one
  # that could forge a line or fill one is refused unlogged, and a pcall
  # loop gets 10 failures logged before the run's calls are refused.
  test "a script cannot write its own text into the log", %{tenant: t} do
    # The test build logs nothing (`level: :none`); this module is serial.
    previous_level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    {:ok, opts} =
      ScriptStep.init(%{
        "direction" => "response",
        "language" => "lua",
        "source" => """
        local forged = "x\\n12:00:00.000 [warning] FORGED LINE " .. string.rep("A", 4096)
        assert(not pcall(resources.get, forged, "k"))
        assert(not pcall(resources.run, "finance.exchange_rate", forged, {}))
        for i = 1, 200 do pcall(resources.get, "finance.no_such_" .. i, "k") end
        return resources.get("finance.vat_code", "SE25").code
        """
      })

    context = %{
      tenant_id: t,
      pipeline_id: "00000000-0000-0000-0000-000000000001",
      pipeline_name: "script",
      step: 1,
      phase: :response_body,
      content_type: "application/json"
    }

    {result, log} = with_log(fn -> ScriptStep.run("{}", opts, context, []) end)

    assert {:error, "resource_error", message} = result
    assert message =~ "10 resource calls of this run failed"

    refute log =~ "FORGED"
    refute log =~ "AAAA"
    logged = log |> String.split("finance.no_such_") |> length() |> Kernel.-(1)
    assert logged in 10..20

    assert {:error, "resource_error", message} =
             run(t, ~s|return resources.get("finance.vat_code\\nforged", "SE25")|)

    assert message =~ "a resource name is 1 to 128"

    assert {:error, "resource_error", message} =
             run(t, ~s|return resources.run("finance.exchange_rate", "convert\\n", {})|)

    assert message =~ "an action name is 1 to 128"
  end

  # The test override is the calling process's, which the sandbox worker
  # does not see: the host is asked directly.
  test "without the :resources feature the host refuses", %{tenant: t} do
    assert {:ok, %{"code" => "SE25"}} = PluginHost.resource_get(t, "finance.vat_code", "SE25")

    Licensing.put_test_override(
      :features,
      Map.put(Map.new(Licensing.configured_features()), :resources, false)
    )

    assert {:error, :unlicensed} =
             PluginHost.resource_get(t, "finance.vat_code", "SE25")
  end

  describe "resources.run" do
    setup %{tenant: t} do
      admin = create_user(%{})
      create_membership(admin, %{id: t}, "tenant_admin")
      ctx = %{tenant_id: t, actor: admin}

      for code <- ~w(EUR SEK USD),
          do:
            {:ok, _} =
              Records.create(Registry.get("finance.currency"), ctx, %{code: code, name: code})

      :ok
    end

    test "stores a day's rates and converts at them", %{tenant: t} do
      assert {:ok, "2 0", _summary} =
               run(t, """
               local r = resources.run("finance.exchange_rate", "record_rates",
                 {base = "EUR", date = "2026-11-24", rates = {SEK = "11.5", USD = "1.15"}})
               return r.stored .. " " .. #r.skipped
               """)

      assert {:ok, "10.00 EUR", _summary} =
               run(t, """
               local c = resources.run("finance.exchange_rate", "convert",
                 {amount = "100", from = "SEK", to = "USD", date = "2026-11-25"})
               return c.result .. " " .. c.via
               """)
    end

    test "a dry run stores nothing: a write answers nil, a read-only action runs",
         %{tenant: t} do
      rates = Registry.get("finance.exchange_rate")

      assert {:ok, "not run", _summary} =
               run(
                 t,
                 """
                 local r = resources.run("finance.exchange_rate", "record_rates",
                   {base = "EUR", date = "2026-11-24", rates = {SEK = "11.5"}})
                 if r == nil then return "not run" end
                 return "stored"
                 """,
                 %{dry_run?: true}
               )

      assert {:ok, %{count: 0}} = Records.list(rates, %{tenant_id: t, actor: %{system: true}})

      {:ok, _stored} =
        PluginHost.resource_run(
          t,
          "finance.exchange_rate",
          "record_rates",
          %{"base" => "EUR", "date" => "2026-11-24", "rates" => %{"SEK" => "11.5"}},
          []
        )

      assert {:ok, "115.00", _summary} =
               run(
                 t,
                 """
                 return resources.run("finance.exchange_rate", "convert",
                   {amount = "10", from = "EUR", to = "SEK", date = "2026-11-24"}).result
                 """,
                 %{dry_run?: true}
               )
    end

    test "a refused input and a closed action fail with resource_error", %{tenant: t} do
      assert {:error, "resource_error", message} =
               run(
                 t,
                 ~s|return resources.run("finance.exchange_rate", "convert", {amount = "1", from = "SEK", to = "GBP"})|
               )

      assert message =~ "convert: "
      assert message =~ "there is no currency GBP"

      assert {:error, "resource_error", message} =
               run(t, ~s|return resources.run("finance.exchange_rate", "create", {})|)

      assert message =~
               "finance.exchange_rate has no action create open to pipelines " <>
                 "(open: record_rates, convert, rate, history)"
    end
  end
end
