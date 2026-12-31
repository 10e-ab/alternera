defmodule Alternera.Plugins.Script.SimulationLinksTest do
  @moduledoc """
  A script's `remember` and `recall` (`Simulator.Links`) where no simulation
  runs, and with a `simulation` variable that names no run of the tenant.
  What they do in a run is `Simulator.RecordedTest`'s.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Plugins.Script.LinkNames
  alias Alternera.TestHelpers

  test "a name a run refuses is said when the script is saved" do
    warnings = &LinkNames.warnings(%{"source" => &1})
    assert [warning] = warnings.(~s[remember("fore|cast", "latest", 1)])
    assert warning =~ ~s(got "fore|cast")
    assert [_empty] = warnings.("return recall('', 1)")
    assert [] = warnings.(~s[-- remember("a|b", 1, 2)\nreturn recall("order", "a|b")])
    assert [] = warnings.("return recall(name, 1)")
  end

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/p",
    path: "/p",
    headers: %{},
    query_string: ""
  }

  defp script(source),
    do: %{
      "id" => "script",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }
    }

  defp run(source, vars \\ %{}, tenant \\ Ecto.UUID.generate()) do
    pipeline =
      %{id: "p", name: "p", tenant_id: tenant}
      |> Map.merge(
        Runner.prepare(%{on_receive: [script(source)]}, %{tenant_id: tenant, pipeline_id: "p"})
      )

    request = if vars == %{}, do: @request, else: Map.put(@request, :pipeline_vars, vars)
    {result, _log} = with_log(fn -> Runner.run_request(pipeline, request) end)
    result
  end

  defp out(result), do: (result.message.pipeline_vars || %{})["out"]

  test "outside a run recall gives the recorded value back and remember does nothing" do
    assert out(run(~s|return recall("order", "100")|)) == "100"
    assert out(run(~s|return recall("order", 100)|)) == 100
    assert out(run(~s|return remember("order", 100, 777)|)) == false
    assert out(run(~s|return recorded == nil|)) == true
  end

  test "the recorded answer is a global of its own" do
    vars = %{"recorded" => %{"res" => %{"status" => 201, "json" => %{"id" => 100}}}}

    assert out(run(~s|return recorded.res.json.id + recorded.res.status|, vars)) == 301
  end

  test "a key that names no run of the tenant fails the step, and writes nothing" do
    vars = %{"simulation" => "#{Ecto.UUID.generate()}|0.0|"}

    for source <- [~s|return remember("order", 100, 777)|, ~s|return recall("order", 100)|] do
      result = run(source, vars)
      assert result.error.type == "store_unavailable"
    end
  end

  test "in a run a recorded value that is neither text nor a number is the script's mistake" do
    vars = %{"simulation" => "a-run|0.0||0|run|unsigned"}

    for source <- [
          ~s|return remember("order", nil, 777)|,
          ~s|return recall("order", {})|,
          # The key's separator in a name.
          ~s|return recall("or\|der", 100)|,
          ~s|return remember("", 100, 777)|
        ] do
      assert run(source, vars).error.type == "store_invalid_value"
    end
  end

  test "a script that read a secret store may not remember: recall would hand it back unmarked" do
    tenant = TestHelpers.create_tenant()

    {:ok, _config} =
      StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
        authorize?: false,
        tenant: tenant.id
      )

    :ok =
      Store.put(tenant.id, {:named, "tokens"}, "partner", "s3cr3t", limits: Store.Limits.new(%{}))

    result =
      run(
        ~s|return remember("token", 1, store.get("tokens", "partner"))|,
        %{"simulation" => "a-run|0.0||0|run|unsigned"},
        tenant.id
      )

    assert result.error.type == "store_refused"
  end

  test "both want a name and a recorded value" do
    assert run(~s|return recall("order")|).error.type == "store_invalid_value"
    assert run(~s|return remember()|).error.type == "store_invalid_value"
  end
end
