defmodule AlterneraProxy.Pipelines.CallersTest do
  @moduledoc """
  `Pipelines.Callers.callers_of/1` finds the tenant's other pipelines that
  call a pipeline: a Call step naming it by id or by name, or a Script whose
  source calls `pipeline.call` with a literal of either, in the flow or On error at
  any depth. The delete guard, `get_pipeline` and the `callers`
  calculation all read it.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  defp create_named(tenant_id, name, sections \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant_id, name: name, host_pattern: "api.example.com"}
      |> Map.merge(sections)
      |> PipelineFactory.to_flow()
    )
    |> Ash.create!(authorize?: false, tenant: tenant_id)
  end

  defp call(id), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => id}}

  defp script(source),
    do: %{"plugin" => "script", "settings" => %{"language" => "lua", "source" => source}}

  test "a pipeline.call passed to pcall is a call, by name or id", %{tenant_id: t} do
    tax = create_named(t, "tax · rate")

    source = ~s|local ok, r = pcall(pipeline.call, "tax · rate", {a = 1}) return r|
    by_name = create_named(t, "by name", %{on_receive: [script(source)]})
    by_id = create_named(t, "by id", %{on_receive: [script("pcall(pipeline.call, '#{tax.id}')")]})

    assert {:ok, callers} = Callers.callers_of(tax)
    assert callers == [%{id: by_id.id, name: "by id"}, %{id: by_name.id, name: "by name"}]
  end

  test "every kind of call, sorted by name, with id and name", %{tenant_id: t} do
    tax = create_named(t, "tax")
    by_id = create_named(t, "zeta", %{on_receive: [call(tax.id)]})

    nested =
      create_named(t, "alpha", %{
        on_send: [
          %{
            "type" => "try",
            "steps" => [call(tax.id)],
            "catches" => [%{"errors" => ["*"], "steps" => [], "then" => "continue"}]
          }
        ]
      })

    lua = create_named(t, "mid", %{on_receive: [script(~s|pipeline.call('tax') return nil|)]})
    _unrelated = create_named(t, "other")

    assert {:ok, callers} = Callers.callers_of(tax)

    assert callers == [
             %{id: nested.id, name: "alpha"},
             %{id: lua.id, name: "mid"},
             %{id: by_id.id, name: "zeta"}
           ]
  end

  test "a pipeline calling itself is not its own caller; nobody calls a new one", %{tenant_id: t} do
    self_caller = create_named(t, "loop")

    {:ok, self_caller} =
      self_caller
      |> Ash.Changeset.for_update(
        :update,
        PipelineFactory.to_flow(%{on_receive: [call(self_caller.id)]})
      )
      |> Ash.update(authorize?: false)

    assert {:ok, []} = Callers.callers_of(self_caller)
  end

  test "another tenant's pipelines never count", %{tenant_id: t} do
    tax = create_named(t, "tax")
    other = AlterneraProxy.TestHelpers.create_tenant().id
    _ = create_named(other, "caller", %{on_receive: [script(~s|pipeline.call("tax")|)]})

    assert {:ok, []} = Callers.callers_of(tax)
  end
end
