defmodule AlterneraProxy.Pipelines.RunnerBodyBudgetTest do
  @moduledoc """
  A file-backed body is read whole inside the step's task, so the task
  claims those bytes from the instance's held-bytes budget before the
  read: the codec's claim covered at most the spool threshold, the rest
  went to disk, and under an unlimited hold that is the whole body. A
  refused claim fails the step as `memory_limit` with nothing read; a
  granted one is given back once the step returns.
  """
  # async: false — the budget's limit is the instance's.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Proxy.HeldBytesBudget

  defmodule Probe do
    use AlterneraProxy.Plugin,
      id: "body_budget_probe",
      name: "Budget probe",
      description: "Tells the test what the budget held while it ran.",
      feature: nil

    @own_body %{in: :request_body, path: nil}

    def init(settings), do: {:ok, settings}

    def signature(_settings, derived),
      do: %{
        derived
        | reads: derived.reads ++ [%{location: @own_body, at: []}],
          writes: derived.writes ++ [%{location: @own_body, at: []}]
      }

    def call(inputs, %{test: pid}, _context) do
      send(pid, {:ran, HeldBytesBudget.stats().held_bytes})
      {:ok, body} = Inputs.read(inputs, @own_body)
      {:ok, [{@own_body, body <> "!"}]}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "budget probe"
  end

  @large :binary.copy("x", 70_000)

  setup do
    dir = Path.join(System.tmp_dir!(), "runner_body_budget_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    before = HeldBytesBudget.set_limit(1_000_000)

    on_exit(fn ->
      HeldBytesBudget.set_limit(before)
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  defp pipeline(sections) do
    Map.merge(
      %{id: "00000000-0000-0000-0000-0000000000bd", name: "Budget", tenant_id: nil},
      sections
    )
  end

  defp probe do
    %{
      plugin: "body_budget_probe",
      id: "probe-1",
      path: "on_receive/0",
      module: Probe,
      feature: nil,
      opts: %{test: self()},
      error: nil,
      needs: [:request_body],
      exchange?: true
    }
  end

  defp held_bytes, do: HeldBytesBudget.stats().held_bytes

  # Claims of processes that died are given back by the budget's monitor,
  # a moment after the step's task is gone.
  defp assert_held_back_to(base, turns \\ 50)
  defp assert_held_back_to(base, 0), do: assert(held_bytes() == base)

  defp assert_held_back_to(base, turns) do
    if held_bytes() == base do
      :ok
    else
      Process.sleep(10)
      assert_held_back_to(base, turns - 1)
    end
  end

  test "the bytes a step reads are claimed while it runs and given back after", %{dir: dir} do
    base = held_bytes()
    body = file_body(dir, @large)

    result = Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, body)

    assert result.body == {:inline, @large <> "!"}
    assert_received {:ran, held}
    assert held >= base + byte_size(@large)
    assert_held_back_to(base)
  end

  test "a refused claim fails the step as memory_limit with nothing read", %{dir: dir} do
    HeldBytesBudget.set_limit(10_000)
    body = file_body(dir, @large)

    result = Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, body)

    assert result.status == :error
    assert result.error.type == "memory_limit"
    assert result.error.message =~ "held-bytes budget"
    assert result.body == body
    refute_received {:ran, _held}
  end

  # The codec claimed an inline body when it held it (`BodyRewrite.claim_hold/2`).
  test "an inline body over the inline threshold claims nothing more" do
    HeldBytesBudget.set_limit(10_000)

    result =
      Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, {:inline, @large})

    assert result.body == {:inline, @large <> "!"}
    assert_received {:ran, _held}
  end
end
