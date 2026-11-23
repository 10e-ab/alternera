defmodule AlterneraProxy.Plugins.ResourceLookupTest do
  @moduledoc """
  The Resource lookup step (spec 069, T050, contracts/surfaces.md §
  "Pipeline step resource_lookup"), run through the runner on the finance
  package's records: a hit, a miss with and without a default, a try that
  catches the miss, the save-time refusals and the licence.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.ResourceLookup
  alias AlterneraProxy.ResourceFixtures.Ordering
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry

  @request %{method: "GET", host: "h", url: "http://h/", path: "/orders", headers: %{}}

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

  defp pipeline(tenant, on_receive) do
    %{id: "p", name: "p", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(%{on_receive: on_receive}, %{tenant_id: tenant, pipeline_id: "p"})
    )
  end

  defp run(tenant, steps, request \\ @request) do
    {result, _log} = with_log(fn -> Runner.run_request(pipeline(tenant, steps), request) end)
    result
  end

  defp step(id, settings),
    do: %{"id" => id, "plugin" => "resource_lookup", "settings" => settings}

  defp lookup(key, extra \\ %{}) do
    Map.merge(
      %{
        "resource" => "finance.vat_code",
        "key" => key,
        "target" => %{"in" => "vars", "name" => "vat"}
      },
      extra
    )
  end

  defp vars(result), do: Map.get(result.message, :pipeline_vars) || %{}

  defp outcome(result, id), do: Enum.find(result.outcomes, &(&1[:id] == id))

  test "the plugin is shipped, gated by :resources" do
    assert {:ok, ResourceLookup} = PluginRegistry.fetch("resource_lookup")
    assert ResourceLookup in PluginRegistry.shipped()
    assert ResourceLookup.__plugin__().feature == :resources
  end

  describe "a lookup" do
    test "a hit writes the record to the target", %{tenant: t} do
      result = run(t, [step("vat", lookup("SE25"))])

      assert result.status == :cont

      assert %{"code" => "SE25", "rate" => rate, "country_code" => "SE"} = vars(result)["vat"]
      assert Decimal.equal?(Decimal.new(rate), Decimal.new("25"))
    end

    test "the key is a template, or a location whose value is the key", %{tenant: t} do
      request = Map.put(@request, :pipeline_vars, %{"code" => "SE25"})

      result = run(t, [step("vat", lookup("${var.code}"))], request)
      assert %{"code" => "SE25"} = vars(result)["vat"]

      result = run(t, [step("vat", lookup(%{"in" => "vars", "name" => "code"}))], request)
      assert %{"code" => "SE25"} = vars(result)["vat"]
    end

    test "a miss with a default writes the default", %{tenant: t} do
      result = run(t, [step("vat", lookup("NOPE", %{"default" => "none"}))])

      assert result.status == :cont
      assert vars(result)["vat"] == "none"

      result = run(t, [step("vat", lookup("NOPE", %{"default" => %{"rate" => "0"}}))])
      assert vars(result)["vat"] == %{"rate" => "0"}
    end

    test "a null default counts as given: the miss writes nothing and goes on", %{tenant: t} do
      result = run(t, [step("vat", lookup("NOPE", %{"default" => nil}))])

      assert result.status == :cont
      refute Map.has_key?(vars(result), "vat")
    end

    test "a miss without a default fails with resource_not_found", %{tenant: t} do
      result = run(t, [step("vat", lookup("NOPE"))])

      assert result.status == :error
      assert result.error.type == "resource_not_found"
      assert result.error.message =~ "finance.vat_code"
    end

    test "a key that resolves to nothing is a miss", %{tenant: t} do
      result = run(t, [step("vat", lookup("${var.absent}"))])

      assert result.status == :error
      assert result.error.type == "resource_not_found"
    end

    test "a try catches resource_not_found by name", %{tenant: t} do
      try_node = %{
        "id" => "try-1",
        "type" => "try",
        "steps" => [step("vat", lookup("NOPE"))],
        "catches" => [
          %{
            "errors" => ["resource_not_found"],
            "then" => "continue",
            "steps" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [%{"type" => "headers", "set" => %{"X-Missing" => "1"}}]
                }
              }
            ]
          }
        ]
      }

      result = run(t, [try_node])

      assert result.status == :cont
      assert result.message.headers["X-Missing"] == "1"
    end

    test "records are the tenant's own", %{tenant: _t} do
      other = create_tenant()
      result = run(other.id, [step("vat", lookup("SE25"))])

      assert result.error.type == "resource_not_found"
    end

    test "without the :resources feature the step records :unlicensed and does not run",
         %{tenant: t} do
      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :resources, false)
      )

      result = run(t, [step("vat", lookup("SE25"))])

      assert outcome(result, "vat").outcome == :unlicensed
      refute Map.has_key?(vars(result), "vat")
    end
  end

  describe "the settings" do
    test "init needs a resource, a key and a target" do
      assert {:ok, _} = ResourceLookup.init(lookup("SE25"))
      assert {:error, [_]} = ResourceLookup.init(Map.delete(lookup("SE25"), "resource"))
      assert {:error, [_]} = ResourceLookup.init(Map.delete(lookup("SE25"), "key"))
      assert {:error, [message]} = ResourceLookup.init(Map.delete(lookup("SE25"), "target"))
      assert message =~ "target"
      assert {:error, [_]} = ResourceLookup.init(lookup("SE25", %{"other" => 1}))
      assert {:error, [_]} = ResourceLookup.init(lookup("SE25", %{"resource" => "vat_code"}))
    end

    test "raises names resource_not_found only without a default" do
      assert "resource_not_found" in ResourceLookup.raises(lookup("SE25"))
      refute "resource_not_found" in ResourceLookup.raises(lookup("SE25", %{"default" => nil}))
      assert "resource_error" in ResourceLookup.raises(lookup("SE25", %{"default" => nil}))
    end

    test "a resource not in this build is refused on a save, naming the step" do
      assert {:error, errors} =
               FlowCheck.check(
                 %{
                   "before" => [
                     step("vat-step", lookup("SE25", %{"resource" => "finance.vat_cod"}))
                   ]
                 },
                 %{},
                 []
               )

      messages = Enum.map(errors, &elem(&1, 1))

      assert Enum.any?(
               messages,
               &(&1 =~ "resource_lookup: no resource `finance.vat_cod` in this build" and
                   &1 =~ "vat-step")
             )
    end

    test "a registered resource with a lookup key passes the save" do
      assert {:ok, _} = FlowCheck.check(%{"before" => [step("vat", lookup("SE25"))]}, %{}, [])
    end

    test "a resource without a lookup key is refused" do
      [entry] = Enum.filter(Registry.entries([Ordering]), &(&1.name == "ordering.parent"))
      assert entry.lookup_key == nil

      assert [message] = ResourceLookup.entry_errors("ordering.parent", entry)
      assert message =~ "ordering.parent"
      assert message =~ "no lookup key"
    end

    test "unlicensed, a new step is refused on a save" do
      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :resources, false)
      )

      assert {:error, errors} =
               FlowCheck.check(%{"before" => [step("vat", lookup("SE25"))]}, %{}, [])

      assert Enum.any?(errors, fn {_path, message} -> message =~ "resources" end)
    end
  end
end
