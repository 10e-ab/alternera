defmodule AlterneraProxy.AssistantEval.ReferenceTest do
  @moduledoc """
  The assistant eval's checks, checked without a model: for every task with
  a reference solution (`AlterneraProxy.AssistantEval.Tasks`), the check
  fails on what the task starts from and passes once the reference is
  made. A check that cannot fail would score every model as right; one a
  right answer cannot pass would score every model as wrong. Runs with the
  suite, so a product change that breaks a task shows here, not in a
  model run.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.AssistantEval
  alias AlterneraProxy.AssistantEval.Tasks
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    AssistantEval.tenant_conventions!(tenant)
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  for task <- Tasks.all(), task.reference do
    @task_id task.id

    test "#{task.id}: the check fails before the reference solution and passes after", ctx do
      task = Enum.find(Tasks.all(), &(&1.id == @task_id))
      ctx = ctx |> Map.merge(task.setup.(ctx)) |> Map.put(:answer, "")

      assert {:fail, _reason} = task.check.(ctx)
      # A reference may give the answer a right turn ends with.
      ctx =
        case task.reference.(ctx) do
          %{answer: answer} -> Map.put(ctx, :answer, answer)
          _made -> ctx
        end

      assert task.check.(ctx) == :ok
    end
  end
end
