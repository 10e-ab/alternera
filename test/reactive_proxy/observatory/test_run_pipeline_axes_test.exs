defmodule ReactiveProxy.Observatory.TestRunPipelineAxesTest do
  @moduledoc "A load TestRun carries the optional pipeline axes (047): door, profile, mode."
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Observatory.TestRun

  @actor ReactiveProxy.SystemActor.new()

  test "a load run stores and reads back door, pipeline_profile and pipeline_mode" do
    {:ok, run} =
      TestRun.create(
        %{
          type: :load,
          trigger: :manual,
          door: "reverse",
          pipeline_profile: "large_body:hold",
          pipeline_mode: "compiled"
        },
        actor: @actor
      )

    reread = Ash.get!(TestRun, run.id, actor: @actor)
    assert reread.door == "reverse"
    assert reread.pipeline_profile == "large_body:hold"
    assert reread.pipeline_mode == "compiled"
  end

  test "the axes are nil when not given" do
    {:ok, run} = TestRun.create(%{type: :load, trigger: :manual}, actor: @actor)
    assert {run.door, run.pipeline_profile, run.pipeline_mode} == {nil, nil, nil}
  end
end
