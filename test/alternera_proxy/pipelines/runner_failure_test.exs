defmodule AlterneraProxy.Pipelines.RunnerFailureTest do
  @moduledoc """
  A step that fails in any way — a raise, a throw, an exit, an invalid
  result, a deliberate `{:error, …}`, or an `init/1` that raises when the
  steps are prepared — is logged with its pipeline, its step and the
  exchange, at the pipeline's `failure_log_level` (a crash as an error), emitted as `[:alternera_proxy, :pipelines, :step, :error]` and
  recorded as failed or unavailable. Under the `fail` policy (the default)
  it ends the walk with a `Runner.Error`; under `continue` the pipeline's
  other steps still run. A step may answer the exchange with
  `{:respond, answer, extras}`, which ends the walk.
  """
  # async: false — the log lines are part of the contract, and the Runner's
  # module log level is global: an async test resetting it on exit would
  # race these captures.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Settings.Defaults

  defmodule Thrower do
    use AlterneraProxy.Plugin,
      id: "thrower",
      name: "Thrower",
      description: "Throws in every phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request, :response, :request_body]
    def request(_request, _opts, _context), do: throw(:thrown)
    def response(_response, _opts, _context), do: throw(:thrown)
    def request_body(_body, _opts, _context), do: throw(:thrown)
    def editor, do: __MODULE__
    def describe(_settings), do: "thrower"
  end

  defmodule Exiter do
    use AlterneraProxy.Plugin,
      id: "exiter",
      name: "Exiter",
      description: "Exits in every phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request, :response, :request_body]
    def request(_request, _opts, _context), do: exit(:gone)
    def response(_response, _opts, _context), do: exit(:gone)
    def request_body(_body, _opts, _context), do: exit(:gone)
    def editor, do: __MODULE__
    def describe(_settings), do: "exiter"
  end

  defmodule Hog do
    use AlterneraProxy.Plugin,
      id: "hog",
      name: "Hog",
      description: "Allocates far past any step's memory limit in the body phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request_body]

    def request_body(body, _opts, _context) do
      list = Enum.to_list(1..40_000_000)
      {:ok, body <> Integer.to_string(length(list)), %{}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "hog"
  end

  defmodule SlowBody do
    use AlterneraProxy.Plugin,
      id: "slow_body",
      name: "Slow body",
      description: "Outlasts any short timeout in the body phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request_body]

    def request_body(body, _opts, _context) do
      Process.sleep(500)
      {:ok, body, %{}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "slow body"
  end

  defmodule WhereAmI do
    use AlterneraProxy.Plugin,
      id: "where_am_i",
      name: "Where am I",
      description: "Tells the test which process ran it.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request_body]

    def request_body(body, %{test: pid}, _context) do
      send(pid, {:ran_in, self()})
      {:ok, body, %{}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "where am i"
  end

  defmodule Raiser do
    use AlterneraProxy.Plugin,
      id: "body_raiser",
      name: "Body raiser",
      description: "Raises in the body phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request_body]
    def request_body(_body, _opts, _context), do: raise("body boom")
    def editor, do: __MODULE__
    def describe(_settings), do: "body raiser"
  end

  defmodule Answerer do
    use AlterneraProxy.Plugin,
      id: "answerer",
      name: "Answerer",
      description: "Answers the exchange.",
      feature: nil

    def init(settings), do: {:ok, settings}
    def requirements(_opts), do: [:request, :response, :request_body]

    def request(_request, opts, _context), do: answer(opts)
    def response(_response, opts, _context), do: answer(opts)
    def request_body(_body, opts, _context), do: answer(opts)

    defp answer(%{"answer" => answer}), do: {:respond, answer, %{}}

    defp answer(_opts),
      do:
        {:respond,
         %{
           status: 418,
           headers: [{"x-teapot", "yes"}],
           body: "short and stout",
           content_type: "text/plain"
         }, %{}}

    def editor, do: __MODULE__
    def describe(_settings), do: "answerer"
  end

  defmodule Failer do
    use AlterneraProxy.Plugin,
      id: "failer",
      name: "Failer",
      description: "Fails on purpose.",
      feature: nil

    def init(settings), do: {:ok, settings}
    def requirements(_opts), do: [:request, :request_body]

    def request(_request, %{"status" => status}, _context),
      do: {:error, :quota, "over quota", status}

    def request(_request, %{"type" => type}, _context), do: {:error, type, "custom"}
    def request(_request, _opts, _context), do: {:error, :quota, "over quota"}
    def request_body(_body, _opts, _context), do: {:error, "body_bad", "bad body"}
    def editor, do: __MODULE__
    def describe(_settings), do: "failer"
  end

  @request %{
    method: "GET",
    host: "api.example.com",
    url: "http://api.example.com/",
    headers: %{},
    id: "0192f0aa-0000-7000-8000-00000000e1d1"
  }

  @append %{
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-After" => "yes"}}]}
  }

  defp pipeline(sections, extra \\ %{}) do
    %{
      id: "00000000-0000-0000-0000-0000000000aa",
      name: "Failing",
      tenant_id: "00000000-0000-0000-0000-000000000000"
    }
    |> Map.merge(sections)
    |> Map.merge(extra)
  end

  # A pipeline that logs its failures as errors, for the tests that read
  # the failure line (the default is debug).
  defp logged(sections), do: pipeline(sections, %{failure_log_level: "error"})

  defp raw(module, extra \\ %{}) do
    Map.merge(
      %{
        plugin: module.__plugin__().id,
        id: module.__plugin__().id <> "-1",
        path: "on_receive/0",
        module: module,
        feature: nil,
        opts: %{},
        error: nil,
        needs: module.requirements(%{})
      },
      extra
    )
  end

  defp continue(step), do: Map.put(step, :policy, :continue)

  defp header_steps, do: Runner.prepare(%{on_receive: [@header]}).flow.request
  defp append_steps, do: Runner.prepare(%{on_receive: [@append]}).flow.request
  defp response_header_steps, do: Runner.prepare(%{on_send: [@header]}).flow.response

  defp attach_step_errors do
    test_pid = self()
    handler = {:runner_failure_test, System.unique_integer()}

    :telemetry.attach(
      handler,
      [:alternera_proxy, :pipelines, :step, :error],
      fn _event, _measurements, metadata, _ -> send(test_pid, {:step_error, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  setup do
    # config/test.exs silences the logger; the failure logs are part of the contract
    # (preparing logs from `Runner.Prepare`, the walk from `Runner`).
    Logger.put_module_level([Runner, Runner.Prepare], :warning)
    on_exit(fn -> Logger.delete_module_level([Runner, Runner.Prepare]) end)
    attach_step_errors()
    :ok
  end

  describe "the step marker the evaluator's double-run guard reads" do
    test "the process is marked once a step ran" do
      Runner.forget_step_ran()
      refute Runner.step_ran?()

      capture_log(fn ->
        Runner.run_request(pipeline(%{on_receive: header_steps()}), @request)
      end)

      assert Runner.step_ran?()
      Runner.forget_step_ran()
      refute Runner.step_ran?()
    end
  end

  describe "a throw or an exit is a crashed step, like a raise" do
    for {module, formatted} <- [{Thrower, "** (throw) :thrown"}, {Exiter, "** (exit) :gone"}] do
      test "#{inspect(module)} in the request phase, under continue" do
        steps = [continue(raw(unquote(module))) | header_steps()]

        log =
          capture_log(fn ->
            result = Runner.run_request(pipeline(%{on_receive: steps}), @request)
            assert result.status == :cont
            assert result.message.headers["X-After"] == "yes"

            assert [
                     %{outcome: :failed, error: error, error_type: "crashed"},
                     %{outcome: :applied}
                   ] = result.outcomes

            assert is_binary(error)
          end)

        assert log =~ "failed in request"
        # The stacktrace goes to the log, at error, beside the failure line.
        assert log =~ "crashed in request"
        assert log =~ unquote(formatted)

        assert_received {:step_error,
                         %{path: "on_receive/0", phase: :request, error_type: "crashed"}}
      end

      test "#{inspect(module)} in the request phase, under fail" do
        steps = [raw(unquote(module)) | header_steps()]

        capture_log(fn ->
          result = Runner.run_request(pipeline(%{on_receive: steps}), @request)
          assert result.status == :error
          assert result.error.type == "crashed"
          refute Map.has_key?(result.message.headers, "X-After")
          assert [%{outcome: :failed}] = result.outcomes
        end)
      end

      test "#{inspect(module)} in the response phase" do
        response = %{status: 200, headers: %{"A" => "b"}}

        capture_log(fn ->
          assert %Result{message: ^response, outcomes: [[%{outcome: :failed}]]} =
                   Runner.run_response(
                     [pipeline(%{on_send: [continue(raw(unquote(module)))]})],
                     response
                   )
        end)

        assert_received {:step_error, %{phase: :response}}
      end

      test "#{inspect(module)} in a body phase" do
        steps = [continue(raw(unquote(module))) | append_steps()]

        capture_log(fn ->
          assert %Result{
                   body: "x!",
                   outcomes: [[%{outcome: :failed}, %{outcome: :applied}]],
                   content_type: nil
                 } =
                   Runner.run_body([pipeline(%{on_receive: steps})], :request_body, "x")
        end)

        assert_received {:step_error, %{phase: :request_body}}
      end
    end

    test "a raise in a body phase is a failed step and, under continue, later steps still run" do
      steps = [continue(raw(Raiser)) | append_steps()]

      capture_log(fn ->
        assert %Result{
                 body: "x!",
                 outcomes: [[%{outcome: :failed, error: "body boom"}, %{outcome: :applied}]]
               } =
                 Runner.run_body([pipeline(%{on_receive: steps})], :request_body, "x")
      end)
    end

    test "a raise in a body phase under fail ends the phase with the body as it was" do
      steps = [raw(Raiser) | append_steps()]

      capture_log(fn ->
        result = Runner.run_body([pipeline(%{on_receive: steps})], :request_body, "x")
        assert result.status == :error
        assert result.body == "x"
        assert result.error.type == "crashed"
        assert %{status: :error} = Runner.stop(result.exchange)
      end)
    end
  end

  # A failure is the pipeline's outcome: its `failure_log_level` says how
  # loud the log is about it (default debug, off for none). A crash is the
  # proxy's fault and an error whatever the pipeline says.
  describe "the level a failure is logged at" do
    defp failure_log(level, steps, module_level) do
      Logger.put_module_level([Runner, Runner.Prepare], module_level)

      capture_log([level: :debug], fn ->
        extra = if level, do: %{failure_log_level: level}, else: %{}
        Runner.run_request(pipeline(%{on_receive: steps}, extra), @request)
      end)
    end

    test "debug by default: out of a log at warning, in one at debug" do
      refute failure_log(nil, [raw(Failer)], :warning) =~ "failed in request"
      assert failure_log(nil, [raw(Failer)], :debug) =~ "[debug] Pipeline"
    end

    test "the pipeline's level" do
      for level <- ~w(info warning error) do
        assert failure_log(level, [raw(Failer)], :debug) =~ "[#{level}] Pipeline"
      end
    end

    test "off logs nothing, but the failure is still emitted" do
      refute failure_log("off", [raw(Failer)], :debug) =~ "failed in request"
      assert_received {:step_error, %{error_type: "quota"}}
    end

    test "a crash is an error whatever the pipeline says" do
      assert failure_log("off", [raw(Thrower)], :debug) =~ "[error] Pipeline"
    end
  end

  # Spec 054 FR-017: the failure line carries the exchange and its trace as
  # Logger metadata, so it can be matched to a trace (`Proxy.TraceContext`).
  describe "the failure line's metadata" do
    test "in the request phase: the exchange, and its own id as the trace" do
      log =
        capture_log([metadata: [:exch_id, :trace_id]], fn ->
          Runner.run_request(logged(%{on_receive: [raw(Failer)]}), @request)
        end)

      assert log =~ "exch_id=#{@request.id}"
      assert log =~ "trace_id=#{String.replace(@request.id, "-", "")}"
    end

    test "in the request phase: the trace the exchange is in" do
      request = Map.put(@request, :trace_id, "4bf92f35-77b3-4da6-a3ce-929d0e0e4736")

      log =
        capture_log([metadata: [:trace_id]], fn ->
          Runner.run_request(logged(%{on_receive: [raw(Failer)]}), request)
        end)

      assert log =~ "trace_id=4bf92f3577b34da6a3ce929d0e0e4736"
    end

    test "in a later phase: from the pipeline's execution data" do
      response = %{status: 200, headers: %{}}

      execution = %{
        exchange_id: @request.id,
        trace_id: "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"
      }

      log =
        capture_log([metadata: [:exch_id, :trace_id]], fn ->
          Runner.run_response(
            [pipeline(%{on_send: [continue(raw(Thrower))]}, %{execution_data: execution})],
            response
          )
        end)

      assert log =~ "exch_id=#{@request.id}"
      assert log =~ "trace_id=4bf92f3577b34da6a3ce929d0e0e4736"
    end
  end

  describe "{:error, type, message}" do
    test "fails the step with the plugin's type and message" do
      capture_log(fn ->
        result = Runner.run_request(pipeline(%{on_receive: [raw(Failer)]}), @request)

        assert %Error{
                 type: "quota",
                 message: "over quota",
                 step_id: "failer-1",
                 pipeline_id: "00000000-0000-0000-0000-0000000000aa",
                 attempt: 1,
                 status: nil
               } = result.error
      end)
    end

    test "may carry a status" do
      capture_log(fn ->
        result =
          Runner.run_request(
            pipeline(%{on_receive: [raw(Failer, %{opts: %{"status" => 429}})]}),
            @request
          )

        assert %Error{type: "quota", status: 429} = result.error
      end)
    end

    test "a type that is not a slug reads as failed" do
      capture_log(fn ->
        result =
          Runner.run_request(
            pipeline(%{on_receive: [raw(Failer, %{opts: %{"type" => "Not A Slug!"}})]}),
            @request
          )

        assert result.error.type == "failed"
      end)
    end

    test "in a body phase" do
      capture_log(fn ->
        result = Runner.run_body([pipeline(%{on_receive: [raw(Failer)]})], :request_body, "x")
        assert %Error{type: "body_bad", message: "bad body"} = result.error
      end)
    end
  end

  describe "{:respond, answer, extras}" do
    test "ends the request walk with the answer; later steps do not run" do
      result =
        Runner.run_request(pipeline(%{on_receive: [raw(Answerer) | header_steps()]}), @request)

      assert result.status == :respond

      assert result.answer == %{
               status: 418,
               headers: [{"x-teapot", "yes"}],
               body: "short and stout",
               content_type: "text/plain"
             }

      refute Map.has_key?(result.message.headers, "X-After")
      assert [%{outcome: :responded, summary: %{status: 418}}] = result.outcomes
    end

    # Response sides unwind inner to outer (FR-016): the answer ends the
    # inner pipeline's side (its later step does not run), and the outer
    # pipeline's response side runs on the answer.
    test "in the response phase stops the side and leaves the answer in the exchange" do
      result =
        Runner.run_response(
          [
            pipeline(%{on_send: response_header_steps()}, %{id: "outer"}),
            pipeline(%{on_send: [raw(Answerer), raw(Thrower)]})
          ],
          %{status: 200, headers: %{}}
        )

      assert result.status == :respond
      assert result.answer.status == 418
      assert {"X-After", "yes"} in result.answer.headers
      assert [[%{outcome: :applied}], [%{outcome: :responded}]] = result.outcomes

      assert %{status: :respond, answer: %{status: 418}, step_id: "answerer-1"} =
               Runner.stop(result.exchange)
    end

    test "in a body phase" do
      result = Runner.run_body([pipeline(%{on_receive: [raw(Answerer)]})], :request_body, "x")
      assert result.status == :respond
      assert result.answer.status == 418
    end

    test "an answer outside 100..599 is an invalid_result failure" do
      capture_log(fn ->
        result =
          Runner.run_request(
            pipeline(%{on_receive: [raw(Answerer, %{opts: %{"answer" => %{status: 99}}})]}),
            @request
          )

        assert result.status == :error
        assert result.error.type == "invalid_result"
      end)
    end

    test "a header value with a line break is an invalid_result failure" do
      capture_log(fn ->
        answer = %{status: 200, headers: [{"x-a", "1\r\nInjected: yes"}], body: ""}

        result =
          Runner.run_request(
            pipeline(%{on_receive: [raw(Answerer, %{opts: %{"answer" => answer}})]}),
            @request
          )

        assert result.error.type == "invalid_result"
      end)
    end

    test "a framing header is an invalid_result failure" do
      capture_log(fn ->
        answer = %{status: 200, headers: [{"Content-Length", "5"}], body: ""}

        result =
          Runner.run_request(
            pipeline(%{on_receive: [raw(Answerer, %{opts: %{"answer" => answer}})]}),
            @request
          )

        assert result.error.type == "invalid_result"
      end)
    end
  end

  describe "the failure log names the exchange" do
    test "in the request phase, from the request's id" do
      log =
        capture_log(fn ->
          Runner.run_request(pipeline(%{on_receive: [raw(Thrower)]}), @request)
        end)

      assert log =~ @request.id
    end

    test "in later phases, from the execution data the engine attached" do
      exchange_id = "0192f0aa-0000-7000-8000-00000000e1d2"

      applied =
        pipeline(%{on_receive: [raw(Thrower)], on_send: [raw(Thrower)]}, %{
          execution_data: %{exchange_id: exchange_id, summary: %{}}
        })

      log = capture_log(fn -> Runner.run_response([applied], %{status: 200, headers: %{}}) end)
      assert log =~ exchange_id

      log = capture_log(fn -> Runner.run_body([applied], :request_body, "x") end)
      assert log =~ exchange_id
    end
  end

  describe "an init/1 that does not return" do
    defmodule BadInit do
      use AlterneraProxy.Plugin,
        id: "bad_init",
        name: "Bad init",
        description: "Raises in init/1.",
        feature: nil

      def init(_settings), do: raise(ArgumentError, "cannot prepare")
      def request(request, _opts, _context), do: {:cont, request}
      def editor, do: __MODULE__
      def describe(_settings), do: "bad init"
    end

    test "is logged, the step is unavailable and never runs; the rest runs" do
      # `Runner.prepare/2` resolves plugins through the registry; a step built
      # with the module directly goes through the same init guard.
      log =
        capture_log(fn ->
          bad = Runner.prepare_with(BadInit, %{}, 0, %{pipeline_name: "Failing"})
          assert bad.module == BadInit
          assert [message] = bad.error
          assert message =~ "cannot prepare"

          result = Runner.run_request(pipeline(%{on_receive: [bad | header_steps()]}), @request)
          assert result.message.headers["X-After"] == "yes"
          assert [%{outcome: :unavailable}, %{outcome: :applied}] = result.outcomes
        end)

      assert log =~ "bad_init"
      assert log =~ "cannot prepare"
    end
  end

  describe "a body step's memory" do
    # Over the inline threshold (64 KiB) a body step runs in a process of
    # its own under a heap limit (`Plugin.Provisional.StepHeap.max_words/1`).
    @large String.duplicate("x", 70_000)

    test "a step that allocates past its limit is stopped and fails with memory_limit" do
      log =
        capture_log(fn ->
          result = Runner.run_body([pipeline(%{on_receive: [raw(Hog)]})], :request_body, @large)
          assert result.status == :error
          assert result.body == @large
          assert result.error.type == "memory_limit"
          assert result.error.message =~ "MiB"
        end)

      assert log =~ "memory"
      assert_received {:step_error, %{phase: :request_body}}
    end

    test "a large body runs the step in a process of its own" do
      step = raw(WhereAmI, %{opts: %{test: self()}})
      Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, @large)
      assert_received {:ran_in, pid}
      refute pid == self()
    end

    test "a small body runs the step in the exchange's process" do
      step = raw(WhereAmI, %{opts: %{test: self()}})
      Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, "small")
      assert_received {:ran_in, pid}
      assert pid == self()
    end

    # The task is killed at the timeout too (`Task.shutdown(:brutal_kill)`),
    # but that is a timeout, never a memory limit.
    test "a step past its timeout in its own process fails with timeout" do
      capture_log(fn ->
        step = raw(SlowBody, %{timeout_ms: 20})
        result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, @large)
        assert result.status == :error
        assert result.body == @large
        assert result.error.type == "timeout"
      end)
    end

    test "an exit in a step's own process is crashed, not a memory limit" do
      capture_log(fn ->
        result = Runner.run_body([pipeline(%{on_receive: [raw(Exiter)]})], :request_body, @large)
        assert result.error.type == "crashed"
      end)
    end

    test "a raise in a step's own process is reported as inline" do
      capture_log(fn ->
        result = Runner.run_body([pipeline(%{on_receive: [raw(Raiser)]})], :request_body, @large)
        assert result.error.type == "crashed"
        assert result.error.message =~ "body boom"
      end)
    end
  end

  # The limit is sized for real steps, not only for the test-only Hog: a
  # step that decodes and re-encodes a JSON body of 16 MiB
  # (`Defaults.in_memory_hold_max_bytes/0`, the former pipeline ceiling)
  # fits under it. Many small objects is the costly shape: each one is a
  # map on the heap.
  describe "a real body step on a JSON body just under the ceiling" do
    setup do
      body = json_body_under(Defaults.in_memory_hold_max_bytes())
      %{body: body, items: length(Jason.decode!(body)["items"])}
    end

    test "a Transform json_set fits under its memory limit", %{body: body, items: items} do
      set = %{"action" => "json_set", "field" => "patched", "value" => "true"}

      steps =
        Runner.prepare(%{
          on_receive: [%{"plugin" => "transform", "settings" => %{"actions" => [set]}}]
        }).flow.request

      result = Runner.run_body([pipeline(%{on_receive: steps})], :request_body, body)

      assert result.status == :cont, inspect(result.error)
      assert [[%{outcome: :applied}]] = result.outcomes
      decoded = Jason.decode!(result.body)
      assert decoded["patched"] == true
      assert length(decoded["items"]) == items
    end

    test "a Lua script that parses the body and writes it back fits under its limit",
         %{body: body, items: items} do
      source = """
      local payload = json.decode(req.body)
      payload.patched = true
      return json.encode(payload)
      """

      script = %{
        "plugin" => "script",
        "settings" => %{"direction" => "request", "language" => "lua", "source" => source}
      }

      steps = Runner.prepare(%{on_receive: [script]}).flow.request
      result = Runner.run_body([pipeline(%{on_receive: steps})], :request_body, body)

      assert result.status == :cont, inspect(result.error)
      assert [[%{outcome: :applied}]] = result.outcomes
      decoded = Jason.decode!(result.body)
      assert decoded["patched"] == true
      assert length(decoded["items"]) == items
    end
  end

  # `{"items":[…]}` with as many small objects as fit in `limit` bytes; the
  # ids all have seven digits, so every item is the same size.
  defp json_body_under(limit) do
    item = fn i -> %{"id" => i, "name" => "item-#{i}", "active" => true, "tags" => ["a", "b"]} end
    per_item = byte_size(Jason.encode!(item.(1_000_000))) + 1
    count = div(limit - 64, per_item)
    body = Jason.encode!(%{"items" => Enum.map(1_000_000..(1_000_000 + count - 1), item)})
    true = byte_size(body) < limit
    body
  end

  # Here rather than in `step_ids_test.exs`, whose tests are async: the
  # Runner's module log level is global, and an async sibling deleting it on
  # exit dropped the lines this test asserts.
  describe "failure logs name the step" do
    defmodule IdsRaiser do
      use AlterneraProxy.Plugin,
        id: "ids_raiser",
        name: "Raiser",
        description: "Raises in the request phase.",
        feature: nil

      def init(_settings), do: {:ok, %{}}
      def request(_request, _opts, _context), do: raise("named boom")
      def editor, do: __MODULE__
      def describe(_settings), do: "raises"
    end

    test "by its path and its id, or its plugin without one" do
      # `continue`, so the second step runs after the first one failed.
      named =
        Runner.prepare_with(IdsRaiser, %{}, 0, %{pipeline_name: "logs"}, "explode",
          policy: :continue
        )

      unnamed =
        Runner.prepare_with(IdsRaiser, %{}, 1, %{pipeline_name: "logs"}, nil, policy: :continue)

      log =
        capture_log(fn ->
          %Result{status: :cont, outcomes: outcomes} =
            Runner.run_request(%{on_receive: [named, unnamed], name: "logs"}, %{headers: %{}})

          assert [%{id: "explode", outcome: :failed}, %{outcome: :failed} = second] = outcomes
          refute Map.has_key?(second, :id)
        end)

      assert log =~ ~s(step before/0 "explode" \(ids_raiser\) failed in request)
      assert log =~ ~s(step before/1 "ids_raiser" \(ids_raiser\) failed in request)
    end
  end
end
