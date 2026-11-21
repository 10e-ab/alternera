defmodule AlterneraProxy.Pipelines.RunnerOverLimitCountTest do
  @moduledoc """
  What a pipeline whose `over_limit` is `"warn"` counts towards its notice
  (`Pipelines.OverLimitNotices`): a body over its limit on traffic counts,
  a preview's run of the same step does not, and a step that both runs on
  a body over the limit and leaves one keeps both lines in its summary.

  The test stands in for the notice process by registering itself under
  its name and reading the casts the runner sends it, so it runs with
  async: false — the name is global, and two modules registering it at
  once would fail.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.OverLimitNotices
  alias AlterneraProxy.Pipelines.Runner

  @number %{
    bytes: 2,
    reason: "body over the limit",
    type: "body_too_large",
    message: "the request body is over the pipeline's body limit of 2 bytes",
    status: 413
  }

  setup do
    # `config/test.exs` leaves the notice process unstarted, so the name is
    # free for this test.
    true = Process.register(self(), OverLimitNotices)
    :ok
  end

  defp grow(value),
    do: %{
      "id" => "grow",
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => value}]}
    }

  defp warns(identity \\ %{}) do
    Runner.prepare_pipeline(
      %{
        id: "p",
        name: "p",
        tenant_id: "t",
        on_receive: [grow("0123456789")],
        on_send: [],
        on_error: [],
        over_limit: "warn"
      },
      Map.merge(%{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"}, identity)
    )
  end

  test "a body over the limit on traffic counts once" do
    result = Runner.run_body([warns()], :request_body, "abc", nil, nil, number: @number, cap: 8)

    assert result.status == :cont
    assert_receive {:"$gen_cast", {:note, {"t", "p"}, "p", :request, 3, 2}}
    refute_receive {:"$gen_cast", {:note, _key, _name, _side, _bytes, _number}}, 50
  end

  test "a preview playing the step counts nothing" do
    pipeline = warns(%{dry_run?: true, run_step_id: "grow"})
    result = Runner.run_body([pipeline], :request_body, "abc", nil, nil, number: @number, cap: 8)

    assert result.status == :cont
    assert result.body == "abc0123456789"
    refute_receive {:"$gen_cast", {:note, _key, _name, _side, _bytes, _number}}, 50
  end

  test "a step that runs on a body over the limit and leaves a larger one keeps both lines" do
    result = Runner.run_body([warns()], :request_body, "abc", nil, nil, number: @number, cap: 8)

    assert [[%{outcome: :applied, summary: %{over_limit: note}}]] = result.outcomes
    assert note =~ "the request body is 3 bytes, over the 2-byte limit; the step ran on it"
    assert note =~ "the request body this step left is 13 bytes, over the 8-byte limit"
  end
end
