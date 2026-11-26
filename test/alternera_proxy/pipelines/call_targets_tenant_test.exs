defmodule AlterneraProxy.Pipelines.CallTargetsTenantTest do
  @moduledoc """
  A pipeline prepared for a run reads its tenant's API definitions and
  schemas under `tenant_id` (`CallTargets.with_tenant_id/2`): a record read
  with some of its fields holds `%Ash.NotLoaded{}` there, which must give
  way to the run's tenant as a missing one does.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.CallTargets
  alias AlterneraProxy.Pipelines.Pipeline

  test "a missing or unloaded tenant becomes the run's, a tenant of its own stays" do
    not_loaded = %Ash.NotLoaded{field: :tenant_id, type: :attribute}

    assert %{tenant_id: "t-1"} = CallTargets.with_tenant_id(%{id: "p"}, "t-1")
    assert %{tenant_id: "t-1"} = CallTargets.with_tenant_id(%{id: "p", tenant_id: nil}, "t-1")

    assert %Pipeline{tenant_id: "t-1"} =
             CallTargets.with_tenant_id(%Pipeline{tenant_id: not_loaded}, "t-1")

    assert %{tenant_id: "own"} = CallTargets.with_tenant_id(%{tenant_id: "own"}, "t-1")
  end

  test "a run's callees are prepared under the run's tenant" do
    pipeline = %{id: "p-1", name: "callee", tenant_id: %Ash.NotLoaded{field: :tenant_id}}

    assert %{"p-1" => {:unprepared, _memo, %{tenant_id: "t-1"}}} =
             CallTargets.lazy_by_id_and_name([pipeline], "t-1")
  end
end
