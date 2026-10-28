defmodule AlterneraProxy.Pipelines.RunnerStepOutputsTest do
  @moduledoc """
  Step outputs at the runner level (spec 056 S2, `contracts/step-outputs.md`
  cases 1, 3, 4, 6 and 9): what each step leaves in the exchange under its
  id (`ex.steps`, keyed `{pipeline_id, call_scope}`), read by later steps
  of the same pipeline and by no other pipeline.

  async: false — the Request step's forward side is stubbed through the
  application env.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.StepOutputs

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # Answers every call with the Agent's response, telling the test what
    # it was asked.
    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})
      {status, headers, body} = Agent.get(__MODULE__, & &1)
      {:ok, %{status: status, headers: headers, body: body, exchange_id: "call-1"}}
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"

  @request %{
    id: "exch-1",
    method: "GET",
    host: "api.test",
    url: "http://api.test/languages",
    path: "/languages",
    headers: %{"accept" => "application/json"}
  }

  @languages ~s({"languages":["sv","en"]})

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    start_supervised!(%{
      id: StubCall,
      start:
        {Agent, :start_link,
         [
           fn ->
             {200, [{"content-type", "application/json"}, {"etag", "\"v1\""}], @languages}
           end,
           [name: StubCall]
         ]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  # ── building blocks ────────────────────────────────────────────────────

  defp pipeline(id, priority, sections) do
    %{id: id, name: id, tenant_id: "t", priority: priority}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id, pipeline_name: id}))
  end

  # A Request with no target (FR-006): its outputs are only kept.
  defp call(id, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "request",
      "settings" =>
        Map.merge(
          %{
            "method" => "GET",
            "url" => "https://backend.example/languages",
            "proxy_user_id" => @user,
            "targets" => []
          },
          extra
        )
    }

  # A Script whose returned value goes to the variable `name`.
  defp to_var(id, name, source),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => name}}]
      }
    }

  # A Script whose value goes to a variable of no interest: a step whose
  # returned value later steps read as its output. (A Script with no target
  # writes its own body.)
  defp produce(id, source), do: to_var(id, "unused", source)

  defp continue(id \\ "next"), do: %{"id" => id, "plugin" => "continue"}

  defp header_is(name, value),
    do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}

  defp quiet(fun) do
    capture_log(fn -> send(self(), {:quiet, fun.()}) end)
    assert_received {:quiet, value}
    value
  end

  # ── case 1 ─────────────────────────────────────────────────────────────

  describe "case 1: a Request with no target, then a Script reading its outputs" do
    test "both run; the Script gets the Request's body, status and a header" do
      p =
        pipeline("P", 100, %{
          flow: [
            call("langs"),
            to_var("pick", "first", "return steps.langs.body.languages[1]"),
            to_var("status", "status", "return steps.langs.status"),
            to_var("etag", "etag", ~s|return steps["langs"].headers["etag"]|),
            continue()
          ]
        })

      {request, applied, true} = Runner.cascade_step(p, @request)

      assert_received {:called, %{url: "https://backend.example/languages"}}
      assert request.pipeline_vars["first"] == "sv"
      assert request.pipeline_vars["status"] == 200
      assert request.pipeline_vars["etag"] == "\"v1\""

      assert [%{id: "langs", outcome: :applied} | _] = applied.step_outcomes
    end

    test "the exchange keeps them under {pipeline_id, call_scope}" do
      p =
        pipeline("P", 100, %{
          flow: [
            produce("make", ~s|return "made"|),
            to_var("read", "got", "return steps.make.body"),
            continue()
          ]
        })

      {request, _applied, true} = Runner.cascade_step(p, @request)
      exchange = Runner.exchange(request)

      assert [{"P", _scope}] = Map.keys(exchange.steps)
      assert [%{"make" => %{"body" => "made"}}] = Map.values(exchange.steps)
      assert request.pipeline_vars["got"] == "made"
    end
  end

  # ── case 3 ─────────────────────────────────────────────────────────────

  describe "case 3: a step in a branch that did not run" do
    test "a later step reads it as missing" do
      choice = %{
        "id" => "pick-branch",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [header_is("X-Branch", "one")],
            "steps" => [produce("in-one", ~s|return "one"|)]
          }
        ],
        "otherwise" => [produce("in-other", ~s|return "other"|)]
      }

      p =
        pipeline("P", 100, %{
          flow: [
            choice,
            to_var("read", "seen", ~s|return tostring(steps["in-one"])|),
            continue()
          ]
        })

      {request, _applied, true} = Runner.cascade_step(p, @request)
      assert request.pipeline_vars["seen"] == "nil"
    end
  end

  # ── case 4 ─────────────────────────────────────────────────────────────

  describe "case 4: a step that reads only outputs follows its predecessor into the body phase" do
    test "a Request whose source is a body Script's output runs after it" do
      shout = produce("shout", "return string.upper(req.body)")

      send_it =
        call("send", %{
          "method" => "POST",
          "source" => %{"in" => "steps", "id" => "shout", "output" => "body"}
        })

      p = pipeline("P", 100, %{flow: [shout, send_it, continue()]})
      post = %{@request | method: "POST"} |> Map.put(:headers, %{"content-type" => "text/plain"})

      {request, applied, true} = Runner.cascade_step(p, post)

      # The head phase sends nothing: the Request follows the body step.
      refute_received {:called, _}

      Runner.run_body([applied], :request_body, "hello", "text/plain", Runner.exchange(request))

      assert_received {:called, %{method: "POST", body: "HELLO"}}
    end
  end

  # ── case 6 ─────────────────────────────────────────────────────────────

  describe "case 6: an output larger than the variable cap" do
    test "the step fails with step_output_too_large" do
      # Over the default `body_inspect_max_bytes` (1 MiB) of a tenant with no
      # settings.
      big = String.duplicate("x", 1_200_000)
      Agent.update(StubCall, fn _ -> {200, [{"content-type", "text/plain"}], big} end)

      p =
        pipeline("P", 100, %{
          flow: [
            call("big"),
            to_var("size", "size", "return #steps.big.body"),
            continue()
          ]
        })

      {_request, applied, _continue?} = quiet(fn -> Runner.cascade_step(p, @request) end)

      assert [%{id: "big", outcome: :failed, error_type: "step_output_too_large"} = out | _] =
               applied.step_outcomes

      # The call was made: its time stays outbound time.
      assert is_integer(out.summary.outbound_us)
    end
  end

  # ── outbound time ──────────────────────────────────────────────────────

  describe "outbound time: what a Request step waited on its calls" do
    test "an applied Request's summary carries its calls' time" do
      p = pipeline("P", 100, %{flow: [call("langs"), continue()]})

      {_request, applied, true} = Runner.cascade_step(p, @request)

      assert [%{id: "langs", outcome: :applied, summary: summary} | _] = applied.step_outcomes
      assert [%{time_us: us, time_ms: ms}] = summary.calls
      assert summary.outbound_us == us
      assert ms == div(us, 1000)
    end

    test "a failed Request keeps it, every attempt counted" do
      Agent.update(StubCall, fn _ -> {503, [], "down"} end)

      p =
        pipeline("P", 100, %{
          flow: [
            call("langs", %{"retry" => %{"max_attempts" => 2, "delay_ms" => 0}}),
            continue()
          ]
        })

      {_request, applied, _continue?} = quiet(fn -> Runner.cascade_step(p, @request) end)

      assert [%{id: "langs", outcome: :failed, error_type: "http_status"} = out | _] =
               applied.step_outcomes

      assert_received {:called, _first}
      assert_received {:called, _second}
      assert is_integer(out.summary.outbound_us)
      # Not part of the error the pipeline's handlers read.
      error = %Runner.Error{type: "x", message: "m", outbound_us: 5}
      refute Map.has_key?(Runner.Error.to_map(error), "outbound_us")
    end
  end

  test "a body handle is sized by its length, before anything reads it" do
    # The file does not exist: reading it would raise.
    assert {:error, message} =
             StepOutputs.check_size(
               %{"body" => {:file, "/nonexistent", 2_000_000}},
               "s",
               1_000_000
             )

    assert message =~ "2000000 bytes, over 1000000"
    assert :ok = StepOutputs.check_size(%{"body" => {:inline, "abc"}}, "s", 3)
  end

  # ── case 9 ─────────────────────────────────────────────────────────────

  describe "case 9: the pivot's outputs" do
    test "a Script below the Continue reads the status the upstream returned" do
      p =
        pipeline("P", 100, %{
          flow: [continue("next"), to_var("read", "upstream_status", "return steps.next.status")]
        })

      {request, applied, true} = Runner.cascade_step(p, @request)

      response = %{status: 203, headers: %{"content-type" => "text/plain"}, body: <<>>}
      result = Runner.run_response([applied], response, Runner.exchange(request))

      assert result.exchange.vars["upstream_status"] == 203

      # The pivot's outcome records them, as a step's does.
      assert [[%{id: "next", outputs: %{"status" => 203, "headers" => %{}} = outputs} | _]] =
               result.outcomes

      assert outputs["headers"]["content-type"] == "text/plain"
    end
  end

  # ── the scope ──────────────────────────────────────────────────────────

  describe "the scope: outputs stay in their pipeline (FR-003)" do
    test "two pipelines with the same step id do not see each other's" do
      a =
        pipeline("A", 10, %{
          flow: [
            produce("x", ~s|return "from A"|),
            to_var("a-read", "a_seen", "return steps.x.body"),
            continue()
          ]
        })

      c =
        pipeline("C", 100, %{
          flow: [
            to_var("before-own", "c_before", "return tostring(steps.x)"),
            produce("x", ~s|return "from C"|),
            to_var("after-own", "c_after", "return steps.x.body"),
            continue()
          ]
        })

      {request, _a, true} = Runner.cascade_step(a, @request)
      {request, _c, true} = Runner.cascade_step(c, request)

      # A's variables are its own (spec 063 S3): put away while C runs.
      assert Runner.exchange(request).var_scopes["A"]["a_seen"] == "from A"
      assert request.pipeline_vars["c_before"] == "nil"
      assert request.pipeline_vars["c_after"] == "from C"

      exchange = Runner.exchange(request)
      keys = exchange.steps |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert keys == ["A", "C"]
    end
  end
end
