defmodule AlterneraProxy.Pipelines.StoreWarningsTest do
  @moduledoc """
  Spec 062 (T021, Q12): saving a pipeline that reads a store nothing in
  the tenant writes and no StoreConfig names is a warning, never an
  error. Store steps and literal names in Lua both count.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.Pipelines.StoreRefs
  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "type" => "continue"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp store(id, op, name),
    do: %{
      "id" => id,
      "plugin" => "store",
      "settings" => %{"operation" => op, "store" => name, "key" => "k"} |> with_value(op)
    }

  defp with_value(settings, op) when op in ["put"], do: Map.put(settings, "value", "v")
  defp with_value(settings, _op), do: settings

  defp script(id, source),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source}
    }

  defp validate(t, before),
    do:
      Validation.validate(
        %{
          name: "p",
          host_pattern: "api.example.com",
          before: before,
          implementation: [@continue]
        },
        tenant_id: t
      )

  defp store_warnings(result), do: Enum.filter(result.warnings, &(&1 =~ "reads store"))

  test "the names a pipeline reads and writes" do
    {reads, writes} =
      StoreRefs.refs([
        store("a", "get", "tokens"),
        store("b", "put", "seen"),
        script(
          "c",
          ~s|local t = store.get('cfg', "k")\nstore.update("counters", "n", {mode = "increment"})|
        )
      ])

    assert reads == MapSet.new(["tokens", "cfg"])
    assert writes == MapSet.new(["seen", "counters"])
  end

  test "a read of a store nothing writes is a warning", %{tenant_id: t} do
    result = validate(t, [store("get", "get", "tokens")])

    assert result.valid
    assert [warning] = store_warnings(result)
    assert warning =~ ~s|"tokens"|
  end

  test "no warning when the same pipeline, another pipeline or a StoreConfig writes it", %{
    tenant_id: t
  } do
    assert [] = store_warnings(validate(t, [store("put", "put", "a"), store("get", "get", "a")]))

    insert_pipeline(%{
      tenant_id: t,
      name: "writer",
      host_pattern: "w.example.com",
      before: [script("w", ~s|store.put("b", "k", 1)|)],
      implementation: [@continue]
    })

    assert [] = store_warnings(validate(t, [store("get", "get", "b")]))

    {:ok, _} = StoreConfig.upsert(t, "c", %{}, authorize?: false, tenant: t)
    assert [] = store_warnings(validate(t, [store("get", "get", "c")]))
  end

  test "a response cache that names a store writes it, container or step", %{tenant_id: t} do
    rewrite = %{
      "id" => "hdr",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]}
    }

    container = %{
      "id" => "cached",
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{"store" => "kept"},
      "steps" => [rewrite]
    }

    assert {_reads, writes} = StoreRefs.refs([container])
    assert writes == MapSet.new(["kept"])

    # A step reading the container's entries back is not warned about.
    assert [] = store_warnings(validate(t, [container, store("get", "get", "kept")]))

    # Nor is a pipeline reading what another pipeline's cache keeps.
    insert_pipeline(%{
      tenant_id: t,
      name: "cacher",
      host_pattern: "c.example.com",
      before: [%{container | "settings" => %{"store" => "shared"}}],
      implementation: [@continue]
    })

    assert [] = store_warnings(validate(t, [store("get", "get", "shared")]))

    # A Response cache step (no container) that names a store writes it too.
    step = %{"id" => "rc", "plugin" => "response_cache", "settings" => %{"store" => "stepped"}}
    assert {_reads, writes} = StoreRefs.refs([step])
    assert writes == MapSet.new(["stepped"])

    # A cache without a store keeps its own and names none.
    assert {reads, writes} = StoreRefs.refs([%{container | "settings" => %{}}])
    assert MapSet.size(reads) == 0 and MapSet.size(writes) == 0
  end
end
