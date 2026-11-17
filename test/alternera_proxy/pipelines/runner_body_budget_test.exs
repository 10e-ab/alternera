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
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Signature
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

  # A response step that reads its own body, and the request's when its
  # settings say so.
  defmodule ResponseProbe do
    use AlterneraProxy.Plugin,
      id: "body_budget_response_probe",
      name: "Budget response probe",
      description: "Tells the test what the budget held and which bodies it read.",
      feature: nil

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
        feature: nil,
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
      request_body = file_body(dir, @large)
      response_body = file_body(dir, :binary.copy("y", 80_000))

      result = response_run(response_probe(false), request_body, response_body)

      assert result.status == :cont
      assert_received {:ran, held, 80_000, nil}
      assert held >= base + 80_000
      assert held < base + 80_000 + byte_size(@large)
      assert_held_back_to(base)
    end

    test "a step that reads the request body is handed it and claims both", %{dir: dir} do
      base = held_bytes()
      request_body = file_body(dir, @large)
      response_body = file_body(dir, :binary.copy("y", 80_000))

      result = response_run(response_probe(true), request_body, response_body)

      assert result.status == :cont
      assert_received {:ran, held, 80_000, 70_000}
      assert held >= base + 80_000 + byte_size(@large)
      assert_held_back_to(base)
    end

    test "a budget that fits only the response body still runs a step that skips the request's",
         %{dir: dir} do
      HeldBytesBudget.set_limit(100_000)
      request_body = file_body(dir, @large)
      response_body = file_body(dir, :binary.copy("y", 80_000))

      assert response_run(response_probe(false), request_body, response_body).status == :cont
      assert_received {:ran, _held, 80_000, nil}

      result = response_run(response_probe(true), request_body, response_body)
      assert result.status == :error
      assert result.error.type == "memory_limit"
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
end
