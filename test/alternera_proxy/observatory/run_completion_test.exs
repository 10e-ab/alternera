defmodule AlterneraProxy.Observatory.RunCompletionTest do
  @moduledoc """
  A run must always leave `:running`. A replicated load run printed its
  spread lines (`51783.0 ± 397.8 (CV 0.8%)`, `987.0 ± 162.1 µs`) from a BEAM
  whose standard output was latin1, so `±` arrived as the lone byte 0xB1;
  Postgres refused the `raw_output`, the completion write failed, and the
  sub-run stayed `:running` — which `PullWorker`'s active-run guard read as
  "a run is executing" and dropped every later trigger for two hours.

  Covered here: the runner BEAM writes UTF-8 under the port env, invalid
  bytes are repaired rather than refused, a failed completion still closes
  the run, and a sub-run orphaned by its finished parent is failed.
  """
  # Grouped with the other modules that broadcast on `observatory:runs`.
  use AlterneraProxy.DataCase, async: true, group: :observatory

  # StuckRunCleanupWorker also sweeps `oban_jobs`.
  @moduletag :use_oban_repo

  alias AlterneraProxy.Observatory.Changes.RepairText
  alias AlterneraProxy.Observatory.StuckRunCleanupWorker
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  @spread_lines """
  reductions/req   51783.0 ± 397.8 (CV 0.8%) reductions
  p50 latency      987.0 ± 162.1 (CV 16.4%) µs
  """

  defp running_load_run(config \\ %{}) do
    run = TestRun.create!(%{type: :load, trigger: :manual, config: config}, actor: @actor)
    TestRun.start!(run.id, %{}, actor: @actor)
  end

  defp complete(run, raw_output) do
    TestWorker.complete_run(
      run.id,
      %{status: :passed, finished_at: DateTime.utc_now(), raw_output: raw_output},
      actor: @actor
    )
  end

  describe "runner output encoding" do
    @tag :tmp_dir
    # The test name and the script stay ASCII: with no locale, Linux decodes
    # file names as latin1 too, and tmp_dir is named after the test.
    test "a runner BEAM spawned with the port env writes plus-minus and micro as UTF-8",
         %{tmp_dir: dir} do
      script = Path.join(dir, "spread.exs")
      File.write!(script, ~S|IO.write("51783.0 ± 397.8 µs")|)

      # No locale at all — what a port under a service manager sees, and what
      # made the BEAM pick latin1.
      no_locale = for var <- ~w(LANG LC_ALL LC_CTYPE), do: {String.to_charlist(var), false}

      # stdout only: on Linux Elixir also warns on stderr about the latin1
      # native name encoding, which is not what this test is about.
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          args: [script],
          env: no_locale ++ TestWorker.sanitized_port_env([])
        ])

      output = collect(port, "")

      assert output == "51783.0 ± 397.8 µs"
      assert String.valid?(output)
    end
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, chunk}} -> collect(port, acc <> chunk)
      {^port, {:exit_status, 0}} -> acc
      {^port, {:exit_status, status}} -> flunk("elixir exited #{status}: #{acc}")
    after
      30_000 -> flunk("elixir did not exit; output so far: #{inspect(acc)}")
    end
  end

  describe "saving raw_output" do
    test "a run whose output has the ± / µ spread lines completes with it saved" do
      run = running_load_run()

      assert {:ok, _} = complete(run, @spread_lines)

      saved = Ash.get!(TestRun, run.id, actor: @actor)
      assert saved.status == :passed
      # Ash's :string trims the surrounding whitespace.
      assert saved.raw_output == String.trim(@spread_lines)
    end

    test "latin1 bytes are stored repaired instead of failing the write" do
      run = running_load_run()
      latin1 = "51783.0 " <> <<0xB1>> <> " 397.8 (CV 0.8%) 987.0 " <> <<0xB5>> <> "s\0end"

      assert {:ok, _} = complete(run, latin1)

      saved = Ash.get!(TestRun, run.id, actor: @actor)
      assert saved.status == :passed
      assert saved.raw_output == "51783.0 � 397.8 (CV 0.8%) 987.0 �s�end"
    end

    test "valid text passes through the repair untouched" do
      assert RepairText.repair(@spread_lines) == @spread_lines
    end
  end

  describe "a failed completion" do
    test "closes the run as :error with the reason instead of leaving it :running" do
      run = running_load_run()

      # A status the attribute refuses: the full write fails as surely as the
      # refused bytes once did.
      assert {:ok, _} =
               TestWorker.complete_run(
                 run.id,
                 %{status: :exploded, finished_at: DateTime.utc_now(), raw_output: "out"},
                 actor: @actor
               )

      saved = Ash.get!(TestRun, run.id, actor: @actor)
      assert saved.status == :error
      assert saved.finished_at
      assert saved.failure_summary =~ "Could not record the run's result"
    end

    test "a run queued straight after a completed replicated run is not blocked" do
      run = running_load_run()
      assert TestRun.has_active_run?(:load, @actor)

      assert {:ok, _} = complete(run, "spread " <> <<0xB1>> <> " line")

      refute TestRun.has_active_run?(:load, @actor)
    end
  end

  describe "StuckRunCleanupWorker and orphaned sub-runs" do
    defp finish_parent(parent, minutes_ago) do
      finished_at = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)

      {:ok, _} =
        TestRun.complete(parent.id, %{status: :passed, finished_at: finished_at}, actor: @actor)
    end

    test "fails a running sub-run whose parent finished more than five minutes ago" do
      parent = running_load_run()
      sub_run = running_load_run(%{"parent_run_id" => parent.id})
      finish_parent(parent, 10)

      assert :ok = StuckRunCleanupWorker.perform(%Oban.Job{})

      saved = Ash.get!(TestRun, sub_run.id, actor: @actor)
      assert saved.status == :failed
      assert saved.failure_summary == "Orphaned: still running after its parent run finished"
      assert saved.raw_output =~ parent.id
    end

    test "leaves a sub-run alone while its parent runs, or just after it finished" do
      running_parent = running_load_run()
      live_sub_run = running_load_run(%{"parent_run_id" => running_parent.id})

      fresh_parent = running_load_run()
      unwinding_sub_run = running_load_run(%{"parent_run_id" => fresh_parent.id})
      finish_parent(fresh_parent, 1)

      assert :ok = StuckRunCleanupWorker.perform(%Oban.Job{})

      for run <- [live_sub_run, unwinding_sub_run] do
        assert Ash.get!(TestRun, run.id, actor: @actor).status == :running
      end
    end
  end
end
