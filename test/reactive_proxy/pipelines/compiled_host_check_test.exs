defmodule ReactiveProxy.Pipelines.CompiledHostCheckTest do
  @moduledoc """
  A compiled tenant's host check is the module's own
  `has_pipelines_for_host?/1`, asked on every request: no per-host verdict
  is written to `:pipelines_cache`. The answer still separates "no pipeline
  names this host" (`:no_host_pipelines`) from "pipelines name it and none
  matched" (`:compiled`, nothing applied).
  """

  # async: false — reads node-wide :pipelines_cache entries.
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Pipelines

  setup do
    tenant = create_tenant(%{name: "Compiled Host Check #{System.unique_integer([:positive])}"})

    pipeline = %{
      "id" => Ecto.UUID.generate(),
      "name" => "erp api",
      "enabled" => true,
      "priority" => 100,
      "host_pattern" => "erp.local",
      "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
      "before" => [],
      "implementation" => [%{"id" => "upstream", "plugin" => "upstream"}],
      "after" => []
    }

    {:ok, _result} = Pipelines.Compiler.compile_pipelines(tenant.id, [pipeline], version: 1)

    on_exit(fn -> Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id) end)

    {:ok, tenant: tenant, pipeline: pipeline}
  end

  defp request(host, path) do
    %{
      method: "GET",
      path: path,
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "http",
      port: 80
    }
  end

  defp apply_compiled(tenant, request),
    do: Pipelines.Engine.apply_pipelines(request, tenant.id, compiled_version_override: 1)

  defp host_verdicts(tenant) do
    :ets.match_object(:pipelines_cache, {{tenant.id, :host_has_pipelines, :_}, :_})
  end

  test "a host no pipeline names takes the fast path", %{tenant: tenant} do
    assert {:ok, tracked, []} = apply_compiled(tenant, request("other.local", "/api/x"))
    assert tracked.pipeline_evaluation_mode == :no_host_pipelines
    assert host_verdicts(tenant) == []
  end

  test "a named host is evaluated by the module", %{tenant: tenant, pipeline: pipeline} do
    assert {:ok, tracked, [applied]} = apply_compiled(tenant, request("ERP.local", "/api/x"))
    assert tracked.pipeline_evaluation_mode == :compiled
    assert applied.id == pipeline["id"]
    assert host_verdicts(tenant) == []
  end

  test "a named host whose conditions miss is a compiled miss, not a host miss",
       %{tenant: tenant} do
    assert {:ok, tracked, []} = apply_compiled(tenant, request("erp.local", "/other"))
    assert tracked.pipeline_evaluation_mode == :compiled
    assert host_verdicts(tenant) == []
  end

  test "the tenant's active compiled version answers without a pin", %{tenant: tenant} do
    module = Pipelines.Compiler.module_name_for_tenant(tenant.id, 1)
    key = {tenant.id, :eval_mode}

    :ets.insert(
      :pipelines_cache,
      {key, {{:compiled, module, 1}, System.monotonic_time(:millisecond)}}
    )

    on_exit(fn -> Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id) end)

    assert {:ok, tracked, [_applied]} =
             Pipelines.Engine.apply_pipelines(request("erp.local", "/api/x"), tenant.id)

    assert tracked.pipeline_evaluation_mode == :compiled

    assert {:ok, tracked, []} =
             Pipelines.Engine.apply_pipelines(request("other.local", "/api/x"), tenant.id)

    assert tracked.pipeline_evaluation_mode == :no_host_pipelines
    assert host_verdicts(tenant) == []
  end

  test "only a host the pattern tier decides is cached, keyed by the module",
       %{tenant: tenant, pipeline: pipeline} do
    patterned = %{pipeline | "id" => Ecto.UUID.generate(), "host_pattern" => "^erp\\..*$"}

    {:ok, %{module_name: module}} =
      Pipelines.Compiler.compile_pipelines(tenant.id, [pipeline, patterned], version: 2)

    mode = {:compiled, module, 2}
    check = &Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, &1, mode)

    assert module.host_check("erp.local") == true
    assert module.host_check("ERP.Other.") == {:pattern, "erp.other"}

    assert check.("erp.local") == :has_pipelines
    assert host_verdicts(tenant) == []

    assert check.("ERP.Other.") == :has_pipelines
    assert check.("zzz.org") == :no_pipelines

    # Two verdicts, and the counter that bounds them.
    assert Enum.sort(host_verdicts(tenant)) == [
             {{tenant.id, :host_has_pipelines, :count}, 2},
             {{tenant.id, :host_has_pipelines, {module, "erp.other"}}, true},
             {{tenant.id, :host_has_pipelines, {module, "zzz.org"}}, false}
           ]

    # A cached verdict answers the next request.
    :ets.insert(:pipelines_cache, {{tenant.id, :host_has_pipelines, {module, "zzz.org"}}, true})
    assert check.("zzz.org") == :has_pipelines

    # The tenant's invalidation drops them with the rest.
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    assert host_verdicts(tenant) == []
  end

  test "host_check/1 of a catch-all or an empty set decides every host", %{tenant: tenant} do
    catch_all = %{
      "id" => Ecto.UUID.generate(),
      "name" => "all",
      "enabled" => true,
      "host_pattern" => "*",
      "implementation" => [%{"id" => "upstream", "plugin" => "upstream"}]
    }

    {:ok, %{module_name: any}} =
      Pipelines.Compiler.compile_pipelines(tenant.id, [catch_all], version: 3)

    {:ok, %{module_name: none}} = Pipelines.Compiler.compile_pipelines(tenant.id, [], version: 4)

    assert any.host_check("anything.example") == true
    assert none.host_check("anything.example") == false
  end

  test "has_pipelines_for_host?/3 answers from the module", %{tenant: tenant} do
    module = Pipelines.Compiler.module_name_for_tenant(tenant.id, 1)
    mode = {:compiled, module, 1}

    assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "erp.local", mode) ==
             :has_pipelines

    assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, "other.local", mode) ==
             :no_pipelines

    assert Pipelines.Evaluator.has_pipelines_for_host?(tenant.id, nil, mode) == :not_cached
    assert host_verdicts(tenant) == []
  end
end
