defmodule AlterneraProxy.Observatory.TestWorkerEmptyRunTest do
  @moduledoc """
  Tests for `TestWorker.record_invisible_load_failure/5`.

  A load run is displayed through its per-protocol sub-runs; the parent is a
  `protocol: nil` wrapper the Observatory list hides unconditionally. Any load
  failure occurring BEFORE the first sub-run exists (pre-run health check,
  missing prerequisites, or a resolution yielding zero protocol/payload
  combinations) would therefore be invisible permanently — not just until
  reload. Each such path records a visible failed sub-run instead.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  defp create_target do
    Target
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "empty-run-target-#{System.unique_integer([:positive])}",
        proxy_host: "203.0.113.7",
        proxy_port: 9999,
        phoenix_scheme: :http,
        phoenix_host: "localhost",
        phoenix_port: 4000,
        system_tenant_id: Ash.UUID.generate(),
        load_tenant_id: Ash.UUID.generate(),
        system_api_key: "sys-key",
        load_api_key: "load-key"
      },
      actor: @actor
    )
    |> Ash.create!()
  end

  defp create_parent_run(target, attrs \\ %{}) do
    base = %{
      type: :load,
      trigger: :manual,
      target_id: target.id,
      git_sha: "abc123",
      git_branch: "main",
      config: %{"target_snapshot" => %{"name" => target.name}}
    }

    TestRun.create!(Map.merge(base, attrs), actor: @actor)
  end

  test "records a visible failed sub-run carrying the requested names" do
    target = create_target()
    parent = create_parent_run(target)
    args = %{"protocols" => ["http3", "bogus"], "payloads" => ["small"]}
    message = "Load run executed NOTHING"

    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "observatory:runs")

    assert {:ok, run} =
             TestWorker.record_invisible_load_failure(
               parent.id,
               args,
               message,
               "No protocol/payload combination to run",
               @actor
             )

    run = Ash.get!(TestRun, run.id, actor: @actor)

    # A non-nil protocol is what makes the row visible: the Observatory list
    # hides load runs with a nil/"" protocol as wrapper parents.
    assert run.protocol == "http3+bogus"
    assert run.payload == "small"
    assert run.type == :load
    assert run.status == :failed
    assert run.failure_summary == "No protocol/payload combination to run"
    assert run.raw_output == message
    assert run.finished_at

    # Attribution is copied from the parent so the row survives the UI's
    # target filter and stays attributable.
    assert run.trigger == :manual
    assert run.target_id == target.id
    assert run.git_sha == "abc123"
    assert run.git_branch == "main"
    assert run.config["target_snapshot"]["name"] == target.name

    # Both events fire so open Observatory tabs insert the row live. Pin the
    # id in the receive pattern: the topic is shared, so other async tests'
    # broadcasts may interleave and must be skipped, not matched.
    run_id = run.id
    assert_receive {:run_created, ^run_id}
    assert_receive {:run_completed, ^run_id}
  end

  test "falls back to \"none\" when nothing was requested" do
    target = create_target()
    parent = create_parent_run(target)

    assert {:ok, run} =
             TestWorker.record_invisible_load_failure(
               parent.id,
               %{},
               "Target unreachable",
               "Target unreachable",
               @actor
             )

    run = Ash.get!(TestRun, run.id, actor: @actor)
    assert run.protocol == "none"
    assert run.payload == "none"
    assert run.status == :failed
    assert run.failure_summary == "Target unreachable"
  end

  test "system runs need no placeholder — their parent is already visible" do
    target = create_target()
    parent = create_parent_run(target, %{type: :system})

    before = run_count()

    assert :ok =
             TestWorker.record_invisible_load_failure(
               parent.id,
               %{},
               "Target unreachable",
               "Target unreachable",
               @actor
             )

    assert run_count() == before
  end

  test "a missing parent is logged, not raised" do
    assert :ok =
             TestWorker.record_invisible_load_failure(
               Ash.UUID.generate(),
               %{},
               "Target unreachable",
               "Target unreachable",
               @actor
             )
  end

  defp run_count do
    TestRun |> Ash.read!(actor: @actor) |> length()
  end
end
