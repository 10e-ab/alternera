defmodule Alternera.Pipelines.RunnerBodyBudgetTest do
  @moduledoc """
  A step that loads bodies over the inline threshold claims its plugin's
  memory factor times their bytes (`Plugin.memory_factor/1`;
  `BodyClaim.default_factor/0` for the probes here, which declare none),
  with no floor, from the instance's held-bytes budget in its task before
  it reads them, inline or spooled. A claim the budget
  cannot take is tried for up to a second, then fails the step as
  `memory_limit` (503 with a `Retry-After` on the request side, 502 on
  the response side); one larger than the whole budget fails at once as
  `body_too_large`. A granted claim is given back once the step returns.
  """
  # async: false — the budget's limit is the instance's.
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.BodyClaim
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugin.Signature
  alias Alternera.Proxy.HeldBytesBudget

  defmodule Probe do
    use Alternera.Plugin,
      id: "body_budget_probe",
      name: "Budget probe",
      description: "Tells the test what the budget held while it ran."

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

  # A response step that reads its own body, and the request's when its
  # settings say so.
  defmodule ResponseProbe do
    use Alternera.Plugin,
      id: "body_budget_response_probe",
      name: "Budget response probe",
      description: "Tells the test what the budget held and which bodies it read."

    @own_body %{in: :response_body, path: nil}
    @request_body %{in: :request_body, path: nil}

    def init(settings), do: {:ok, settings}

    def signature(settings, derived) do
      reads = if settings[:request?], do: [@own_body, @request_body], else: [@own_body]
      %{derived | reads: derived.reads ++ Enum.map(reads, &%{location: &1, at: []})}
    end

    def call(inputs, %{test: pid} = settings, _context) do
      {:ok, own} = Inputs.read(inputs, @own_body)

      request =
        if settings[:request?],
          do: Inputs.read(inputs, @request_body) |> elem(1) |> byte_size()

      send(pid, {:ran, HeldBytesBudget.stats().held_bytes, byte_size(own), request})
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "budget response probe"
  end

  # A function, not a module attribute: an attribute's megabyte would be
  # compiled into every test that names it, seconds of load time.
  defp large, do: :binary.copy("x", 1_000_000)
  @factor BodyClaim.default_factor()

  setup do
    dir = Path.join(System.tmp_dir!(), "runner_body_budget_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    before = HeldBytesBudget.set_limit(200_000_000)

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
      opts: %{test: self()},
      error: nil,
      needs: [:request_body],
      exchange?: true
    }
  end

  defp held_bytes, do: HeldBytesBudget.stats().held_bytes

  # A step's claim waits the claim wait (10 s by default) or half the
  # step's time, whichever is less: five seconds here. A test of a claim
  # that is refused after its wait needs only some wait, so it sets 200 ms;
  # the wait it asserts is read through the same setting.
  @short_claim_wait_ms 200

  defp short_claim_wait do
    before = Application.get_env(:alternera, :proxy, [])

    Application.put_env(
      :alternera,
      :proxy,
      Keyword.put(before, :held_memory_claim_wait_ms, @short_claim_wait_ms)
    )

    on_exit(fn -> Application.put_env(:alternera, :proxy, before) end)
  end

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

  test "a step claims its factor times the bytes it reads while it runs, and gives them back",
       %{dir: dir} do
    base = held_bytes()
    body = file_body(dir, large())

    result = Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, body)

    assert result.body == {:inline, large() <> "!"}
    assert_received {:ran, held}
    assert held >= base + @factor * byte_size(large())
    assert_held_back_to(base)
  end

  test "an inline body over the inline threshold claims as a spooled one does" do
    base = held_bytes()

    result =
      Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, {:inline, large()})

    assert result.body == {:inline, large() <> "!"}
    assert_received {:ran, held}
    assert held >= base + @factor * byte_size(large())
  end

  test "a step on a held body records the most memory its process reached and its limit",
       %{dir: dir} do
    result =
      Runner.run_body(
        [pipeline(%{on_receive: [probe()]})],
        :request_body,
        file_body(dir, large())
      )

    assert [[outcome]] = result.outcomes
    # The body read, and the step's copy of it with "!".
    assert outcome.memory_peak_bytes >= 2 * byte_size(large())
    assert outcome.memory_limit_bytes == StepHeap.max_words(byte_size(large())) * 8
    assert outcome.memory_peak_bytes < outcome.memory_limit_bytes
  end

  test "a step in a task without a heap limit (a Request's) is not metered" do
    step = Map.put(probe(), :run_in_task?, true)

    result =
      Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, {:inline, "small"})

    assert [[outcome]] = result.outcomes
    refute Map.has_key?(outcome, :memory_peak_bytes)
  end

  test "a step on a small inline body runs in the exchange's process and records no memory" do
    result =
      Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, {:inline, "small"})

    assert [[outcome]] = result.outcomes
    refute Map.has_key?(outcome, :memory_peak_bytes)
  end

  test "Prepare keeps the memory factor a step's plugin declares, nil for none" do
    factor = fn step ->
      %{flow: %{request: [prepared]}} = Runner.prepare(%{on_receive: [step]})
      prepared.memory_factor
    end

    transform = fn actions ->
      %{"plugin" => "transform", "settings" => %{"actions" => actions}}
    end

    assert factor.(transform.([%{"action" => "append", "value" => "!"}])) == 8

    assert factor.(
             transform.([
               %{"action" => "append", "value" => "!"},
               %{"action" => "json_remove", "field" => "a"}
             ])
           ) == 16

    assert factor.(%{"plugin" => "validate", "settings" => %{"schema" => %{"type" => "object"}}}) ==
             14

    assert factor.(%{
             "plugin" => "map",
             "settings" => %{"fields" => [%{"to" => "a", "from" => "b"}]}
           }) == 16

    assert factor.(%{"plugin" => "fail", "settings" => %{}}) == nil
  end

  test "a step's outcome records the factor it reserved at and the bytes it came to",
       %{dir: dir} do
    step = Map.put(probe(), :memory_factor, 3)

    result =
      Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, file_body(dir, large()))

    assert [[outcome]] = result.outcomes
    assert outcome.memory_factor == 3
    assert outcome.memory_claim_bytes == 3 * byte_size(large())
    # It did not wait for the memory: at most the clock's millisecond turned
    # while it was claimed, or the machine was busy.
    assert Map.get(outcome, :memory_claim_wait_ms, 0) < 100
  end

  test "a step on a small inline body reserves nothing and records no factor" do
    result =
      Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, {:inline, "small"})

    assert [[outcome]] = result.outcomes
    refute Map.has_key?(outcome, :memory_factor)
  end

  test "a step whose plugin declares a memory factor claims that factor", %{dir: dir} do
    base = held_bytes()
    step = Map.put(probe(), :memory_factor, 2)

    Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, file_body(dir, large()))

    assert_received {:ran, held}
    assert held >= base + 2 * byte_size(large())
    assert held < base + @factor * byte_size(large())
  end

  test "a small body claims its factor times its bytes with no floor, one within the inline threshold nothing",
       %{dir: dir} do
    base = held_bytes()
    small = :binary.copy("x", 70_000)

    Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, file_body(dir, small))
    assert_received {:ran, held}
    assert held >= base + @factor * byte_size(small)
    assert held < base + 8 * 1_048_576

    HeldBytesBudget.set_limit(1)
    tiny = {:inline, "tiny"}

    assert Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, tiny).status ==
             :cont

    assert_received {:ran, _held}
  end

  test "a claim the budget cannot take fails the request step at 503 after a wait", %{dir: dir} do
    short_claim_wait()
    HeldBytesBudget.set_limit(held_bytes() + 25 * 1_048_576)
    {:ok, taken} = HeldBytesBudget.claim(20 * 1_048_576)
    on_exit(fn -> HeldBytesBudget.release(taken) end)
    body = file_body(dir, large())

    started = System.monotonic_time(:millisecond)
    result = Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, body)
    waited = System.monotonic_time(:millisecond) - started

    assert result.status == :error
    assert result.error.type == "memory_limit"
    assert result.error.status == 503
    assert result.error.retry_after_ms == max(HeldBytesBudget.claim_wait_ms(), 2_000)
    assert result.error.message =~ "held-bytes budget could not take"
    assert result.body == body
    assert waited >= @short_claim_wait_ms - 20
    refute_received {:ran, _held}
    # Refused, it reserved nothing.
    refute Enum.any?(List.flatten(result.outcomes), &Map.has_key?(&1, :memory_factor))
  end

  test "on the response side a claim the budget cannot take fails at 502, with no Retry-After",
       %{dir: dir} do
    short_claim_wait()
    HeldBytesBudget.set_limit(held_bytes() + 25 * 1_048_576)
    {:ok, taken} = HeldBytesBudget.claim(20 * 1_048_576)
    on_exit(fn -> HeldBytesBudget.release(taken) end)

    result =
      Runner.run_body(
        [pipeline(%{on_send: [response_probe(false)]})],
        :response_body,
        file_body(dir, large()),
        nil,
        Runner.exchange(%{headers: %{}})
      )

    assert result.status == :error
    assert result.error.type == "memory_limit"
    assert result.error.status == 502
    assert result.error.retry_after_ms == nil
  end

  test "a claim the budget takes while the step waits runs the step", %{dir: dir} do
    HeldBytesBudget.set_limit(held_bytes() + 25 * 1_048_576)
    test = self()

    holder =
      spawn(fn ->
        {:ok, taken} = HeldBytesBudget.claim(20 * 1_048_576)
        send(test, :taken)

        receive do
          :release -> HeldBytesBudget.release(taken)
        end
      end)

    assert_receive :taken

    # The holder lets go 50 ms after the step's claim is seen in line, so
    # the step has waited whatever the machine's speed.
    spawn(fn ->
      await_waiting()
      Process.send_after(holder, :release, 50)
    end)

    result =
      Runner.run_body(
        [pipeline(%{on_receive: [probe()]})],
        :request_body,
        file_body(dir, large())
      )

    assert result.status == :cont
    assert_received {:ran, _held}
    # How long it waited in line for the memory is on its outcome.
    assert [[%{memory_claim_wait_ms: waited}]] = result.outcomes
    assert waited >= 40
  end

  defp await_waiting do
    if HeldBytesBudget.stats().waiting >= 1 do
      :ok
    else
      Process.sleep(1)
      await_waiting()
    end
  end

  test "a claim larger than the whole budget fails at once as the body's size", %{dir: dir} do
    HeldBytesBudget.set_limit(5 * 1_048_576)
    body = file_body(dir, large())

    started = System.monotonic_time(:millisecond)
    result = Runner.run_body([pipeline(%{on_receive: [probe()]})], :request_body, body)

    assert System.monotonic_time(:millisecond) - started < 500
    assert result.status == :error
    assert result.error.type == "body_too_large"
    assert result.error.status == 413
    assert result.error.message =~ "whole held-bytes budget"
    assert result.body == body
    refute_received {:ran, _held}
  end

  # A step is handed only the bodies its signature reads or writes, besides
  # its phase's own (`Prepare`'s `view_bodies`): the runner reads, claims
  # and counts no other.
  describe "the bodies a step's view carries" do
    defp response_probe(request?) do
      opts = %{test: self(), request?: request?}
      adapter = CallAdapter.extras(ResponseProbe, opts)

      %{
        plugin: "body_budget_response_probe",
        id: "response-probe-1",
        path: "on_send/0",
        module: ResponseProbe,
        opts: opts,
        adapter: adapter,
        error: nil,
        needs: [:response_body],
        exchange?: true,
        # As `Prepare` sets it.
        view_bodies: Signature.bodies(adapter.signature)
      }
    end

    defp response_run(step, request_body, response_body) do
      exchange = %{Runner.exchange(%{headers: %{}}) | request_body: request_body}

      Runner.run_body(
        [pipeline(%{on_send: [step]})],
        :response_body,
        response_body,
        nil,
        exchange
      )
    end

    test "a step that does not read the request body claims only its own", %{dir: dir} do
      base = held_bytes()
      request_body = file_body(dir, large())
      response_body = file_body(dir, :binary.copy("y", 1_200_000))

      result = response_run(response_probe(false), request_body, response_body)

      assert result.status == :cont
      assert_received {:ran, held, 1_200_000, nil}
      assert held >= base + @factor * 1_200_000
      assert held < base + @factor * (1_200_000 + byte_size(large()))
      assert_held_back_to(base)
    end

    test "a step that reads the request body is handed it and claims both", %{dir: dir} do
      base = held_bytes()
      request_body = file_body(dir, large())
      response_body = file_body(dir, :binary.copy("y", 1_200_000))

      result = response_run(response_probe(true), request_body, response_body)

      assert result.status == :cont
      assert_received {:ran, held, 1_200_000, 1_000_000}
      assert held >= base + @factor * (1_200_000 + byte_size(large()))
      assert_held_back_to(base)
    end

    test "a budget that fits only the response body still runs a step that skips the request's",
         %{dir: dir} do
      # 12 MB for the response body alone, 22 MB with the request's.
      HeldBytesBudget.set_limit(15_000_000)
      request_body = file_body(dir, large())
      response_body = file_body(dir, :binary.copy("y", 1_200_000))

      assert response_run(response_probe(false), request_body, response_body).status == :cont
      assert_received {:ran, _held, 1_200_000, nil}

      result = response_run(response_probe(true), request_body, response_body)
      assert result.status == :error
      assert result.error.type == "body_too_large"
      assert result.error.status == 502
    end

    test "Prepare lists the bodies a Script reads, the request's only when it reads req.body" do
      prepared = fn source ->
        step = %{
          "id" => "s",
          "plugin" => "script",
          "settings" => %{"language" => "lua", "source" => source}
        }

        %{flow: %{response: [prepared]}} = Runner.prepare(%{on_send: [step]})
        prepared.view_bodies
      end

      own = prepared.("return string.upper(res.body)")
      both = prepared.("return req.body .. res.body")

      assert :response_body in own
      refute :request_body in own
      assert :request_body in both
      assert :response_body in both
    end
  end

  test "a claim that fits the limit as set is the load, not the size, while memory pressure lowers it" do
    HeldBytesBudget.set_limit(200_000_000)
    :ok = HeldBytesBudget.scale_limit(10)
    on_exit(fn -> HeldBytesBudget.scale_limit(100) end)

    # 3 MB of bodies claim 30 MB: over the 20 MB in force, within the 200 MB set.
    assert {:error, %{kind: :busy, limit: 200_000_000}} = BodyClaim.claim(3_000_000, 0)
    assert {:error, %{kind: :size}} = BodyClaim.claim(30_000_000, 0)
    # Refused claims are not noted as reserved.
    assert BodyClaim.take_noted() == nil
  end

  test "an inline step's claims wait at most a second and half its time, and the wait before comes back" do
    Process.delete({BodyClaim, :wait_until})
    assert BodyClaim.wait_left() <= 1_000

    before = BodyClaim.put_inline_wait(60_000)
    assert BodyClaim.wait_left() in 900..1_000
    BodyClaim.restore_wait(before)

    before = BodyClaim.put_inline_wait(400)
    assert BodyClaim.wait_left() <= 200
    BodyClaim.restore_wait(before)
    assert Process.get({BodyClaim, :wait_until}) == nil

    BodyClaim.put_wait(5_000)
    before = BodyClaim.put_inline_wait(60_000)
    BodyClaim.restore_wait(before)
    assert BodyClaim.wait_left() > 1_000
  end
end
