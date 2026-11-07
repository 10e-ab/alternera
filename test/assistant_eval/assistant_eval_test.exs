defmodule AlterneraProxy.AssistantEval.Test do
  @moduledoc """
  The assistant eval with a real model (`AlterneraProxy.AssistantEval`).
  Excluded from the suite: run it with `mix assistant.eval`, which names
  the model and summarises the results. A task that fails is a result, not
  a broken build, so these tests pass whatever the model does; only a
  harness error fails one.

  `ASSISTANT_EVAL_TASKS` (ids, comma-separated) runs a subset.
  """
  # async: false — serves the endpoint on a real port and sets the
  # application env, as `ApiBackendTest` does; and a local model answers
  # one request at a time.
  #
  # Not a `DataCase`: its shared sandbox puts every process (the MCP
  # endpoint's requests, the conversation, the turn) on one database
  # connection, where a server has a pool. The sandbox's :auto mode gives
  # each process a connection of its own, as in production, and keeps what
  # the tasks write: `mix assistant.eval` runs on a database of its own
  # (`MIX_TEST_PARTITION=_assistant_eval`), and every task makes a tenant
  # of its own.
  use ExUnit.Case, async: false

  alias AlterneraProxy.AssistantEval
  alias AlterneraProxy.AssistantEval.Tasks
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :assistant_eval
  @moduletag timeout: :infinity

  only =
    case System.get_env("ASSISTANT_EVAL_TASKS") do
      value when value in [nil, ""] -> nil
      value -> String.split(value, ",", trim: true)
    end

  setup_all do
    Sandbox.mode(AlterneraProxy.Repo, :auto)
    :ok
  end

  setup do
    config = AssistantEval.config()
    if is_nil(config.model), do: raise("ASSISTANT_EVAL_MODEL is not set")
    Map.put(AssistantEval.setup_environment(config), :config, config)
  end

  for task <- Tasks.all(), is_nil(only) or task.id in only do
    @task_id task.id

    test task.id, ctx do
      task = Enum.find(Tasks.all(), &(&1.id == @task_id))
      result = AssistantEval.run(task, ctx, ctx.config)

      IO.puts(
        "\n[assistant eval] #{result.task}: #{if result.passed, do: "PASS", else: "FAIL"}" <>
          " in #{div(result.wall_ms, 1000)} s, #{result.model_calls} model calls, " <>
          "#{length(result.tool_calls)} tool calls" <>
          if(result.reason, do: " — #{result.reason}", else: "")
      )
    end
  end
end
