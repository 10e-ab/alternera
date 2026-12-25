defmodule Alternera.Pipelines.TestRunTest do
  @moduledoc """
  Spec 067 S2 (T011, contracts/run-result.md): a pipeline test runs its
  saved request through the tenant's pipelines as the cascade takes it,
  the upstream and every Request step's call answered from stubs, on a
  private store, and reports one of the outcomes of FR-029.

  async: false: the Request step's forward side is replaced through the
  application env, so a real call would reach the test (none may).
  """
  use Alternera.DataCase, async: false

  import Alternera.TenantVarFixtures

  alias Alternera.DataRedactor
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Table
  alias Alternera.Pipelines.TestRun
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.TestHelpers
  alias Alternera.Testing.Assertions.StepRuns
  alias Alternera.Testing.Assertions.StepSummaryAssertion

  defmodule RefusingCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})
      {:error, :a_test_run_made_a_call}
    end
  end

  setup do
    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, RefusingCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
    end)

    tenant = TestHelpers.create_tenant()

    client =
      TestHelpers.create_client(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    %{tenant: tenant.id, client: client}
  end

  # ── building blocks ────────────────────────────────────────────────────

  defp pipeline(id, attrs) do
    Map.merge(
      %{
        id: id,
        name: id,
        priority: 100,
        enabled: true,
        host_pattern: "parts.example",
        conditions: [],
        before: [],
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [],
        on_error: []
      },
      attrs
    )
  end

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp token_step(client),
    do: %{
      "id" => "token",
      "plugin" => "request",
      "settings" => %{
        "url" => "https://auth.example/token",
        "method" => "POST",
        "target" => %{"in" => "vars", "name" => "token"},
        "as_client_id" => client.id
      }
    }

  defp input(path \\ "/parts/1"),
    do: %{
      method: "GET",
      url: "http://parts.example" <> path,
      headers: %{"accept" => "application/json"},
      body: nil
    }

  defp upstream(body \\ ~s({"partNo":"100000001D"})),
    do: %{
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_storage_type: "inline_text",
      response_text_body: body,
      response_body_size: byte_size(body)
    }

  defp call_stub(step_id, ordinal, body),
    do: %{
      pipeline_id: "endpoint",
      step_id: step_id,
      ordinal: ordinal,
      method: "POST",
      url: "https://auth.example/token",
      request_headers: %{},
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_storage_type: "inline_text",
      response_text_body: body,
      response_body_size: byte_size(body)
    }

  defp test_case(attrs \\ %{}),
    do:
      Map.merge(
        %{owner_id: "endpoint", input: input(), upstream: upstream(), calls: [], seed: []},
        attrs
      )

  defp run(test, pipelines, tenant),
    do:
      TestRun.run(test, pipelines,
        tenant_id: tenant,
        body_transformations_enabled: true,
        body_cap: 1_048_576
      )

  # Snapshot a first run, then run again against those expectations.
  defp snapshot_then_run(test, pipelines, after_pipelines, tenant) do
    first = run(test, pipelines, tenant)
    assert first.outcome == :passed, inspect(first.detail)
    expectations = Compare.snapshot(first.observed)
    run(Map.put(test, :expectations, expectations), after_pipelines, tenant)
  end

  # ── outcomes ───────────────────────────────────────────────────────────

  describe "passed and failed" do
    test "the same pipelines give the snapshot again", %{tenant: t} do
      pipelines = [pipeline("endpoint", %{after: [set_header("tag", "X-Part", "1")]})]
      result = snapshot_then_run(test_case(), pipelines, pipelines, t)

      assert result.outcome == :passed
      assert result.assertion_results.failed_count == 0
      assert result.observed.response.headers["X-Part"] == "1"
      assert result.observed.answered_by.kind == :forward
      assert result.observed.answered_by.pipeline_id == "endpoint"
      assert result.observed.upstream_request.url == "http://parts.example/parts/1"
    end

    test "a changed step fails, naming what differs", %{tenant: t} do
      before = [pipeline("endpoint", %{after: [set_header("tag", "X-Part", "1")]})]
      changed = [pipeline("endpoint", %{after: [set_header("tag", "X-Part", "2")]})]

      result = snapshot_then_run(test_case(), before, changed, t)

      assert result.outcome == :failed
      assert [%{type: "response_header"}] = result.detail.failed
    end

    test "a wrapper's change fails the tests of the pipelines it wraps", %{tenant: t} do
      wrapper = fn value ->
        pipeline("wrapper", %{
          priority: 10,
          implementation: [%{"id" => "next", "type" => "continue"}],
          after: [set_header("wrapped", "X-Wrapped", value)]
        })
      end

      endpoint = pipeline("endpoint", %{})

      result =
        snapshot_then_run(test_case(), [wrapper.("1"), endpoint], [wrapper.("2"), endpoint], t)

      assert result.outcome == :failed
    end

    # The whole chain as the codecs run it (`BodyRewrite.run_opts/2`): the
    # endpoint's Warn raises the hold past the exchange's number, and the
    # wrapper still meets the number as a refusal, though its step leaves
    # the body as it was.
    test "a hold a Warn pipeline raises still refuses a wrapper past the number",
         %{tenant: t} do
      body_step = fn id, action, value ->
        %{
          "id" => id,
          "plugin" => "transform",
          "settings" => %{"actions" => [%{"action" => action, "value" => value}]}
        }
      end

      wrapper =
        pipeline("wrapper", %{
          priority: 10,
          body_max_bytes: 30,
          implementation: [%{"id" => "next", "type" => "continue"}],
          after: [body_step.("same", "append", "")]
        })

      endpoint =
        pipeline("endpoint", %{
          body_max_bytes: 10,
          over_limit: "warn",
          after: [body_step.("mark", "prepend", ">")]
        })

      run = fn size ->
        TestRun.run(
          test_case(%{upstream: upstream(String.duplicate("a", size))}),
          [wrapper, endpoint],
          tenant_id: t,
          body_transformations_enabled: true,
          body_cap: 20
        )
      end

      assert run.(50).observed.response.status == 502

      within = run.(25).observed.response
      assert within.status == 200
      assert within.body == ">" <> String.duplicate("a", 25)
    end

    test "a pipeline error is a completed result, compared as any answer", %{tenant: t} do
      refusing =
        pipeline("endpoint", %{
          before: [
            %{
              "id" => "refuse",
              "plugin" => "fail",
              "settings" => %{"type" => "bad_request", "message" => "no", "status" => 400}
            }
          ]
        })

      result = snapshot_then_run(test_case(), [refusing], [refusing], t)

      assert result.outcome == :passed
      assert result.observed.response.status == 400
      assert result.observed.upstream_request == nil
    end
  end

  test "stopped matching names the owner and what no longer holds", %{tenant: t} do
    moved = [pipeline("endpoint", %{host_pattern: "other.example"})]
    result = run(test_case(), moved, t)

    assert result.outcome == :stopped_matching
    assert result.detail.pipeline_id == "endpoint"
    assert %{kind: "host"} = result.detail.condition
  end

  test "answered by another names the pipeline that answered", %{tenant: t} do
    maintenance =
      pipeline("maintenance", %{
        priority: 1,
        implementation: [
          %{
            "id" => "closed",
            "plugin" => "respond",
            "settings" => %{"status" => 503, "body" => "x"}
          }
        ]
      })

    result = run(test_case(), [maintenance, pipeline("endpoint", %{})], t)

    assert result.outcome == :answered_by_another
    assert result.detail.pipeline_id == "maintenance"
  end

  test "a disabled owner does not run", %{tenant: t} do
    result = run(test_case(), [pipeline("endpoint", %{enabled: false})], t)
    assert result.outcome == :disabled
    assert result.observed == nil
  end

  test "reaching the upstream without a stub is an error, and nothing is sent", %{tenant: t} do
    result = run(test_case(%{upstream: nil}), [pipeline("endpoint", %{})], t)

    assert result.outcome == :error
    assert result.detail.reason == :no_stub_for_upstream
    refute_received {:called, _}
  end

  # ── call stubs ─────────────────────────────────────────────────────────

  describe "Request steps" do
    test "a call is answered from its stub; nothing is sent",
         %{tenant: t, client: user} do
      endpoint =
        pipeline("endpoint", %{
          before: [
            token_step(user),
            set_header("auth", "Authorization", "Bearer ${var.token.access_token}")
          ]
        })

      test = test_case(%{calls: [call_stub("token", 0, ~s({"access_token":"t1"}))]})
      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["Authorization"] == "Bearer t1"
      refute_received {:called, _}
    end

    test "a call inside an Async runs in place, answered from its stub; nothing starts",
         %{tenant: t, client: user} do
      async = %{
        "id" => "audit",
        "type" => "async",
        "settings" => %{"inputs" => [%{"name" => "part", "value" => "${path}"}]},
        "steps" => [token_step(user)]
      }

      endpoint = pipeline("endpoint", %{before: [async, set_header("after", "X-After", "yes")]})
      test = test_case(%{calls: [call_stub("token", 0, ~s({"access_token":"t1"}))]})
      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-After"] == "yes"

      assert %{outcome: :started, summary: %{dry_run: true, inline: true}, calls: [token]} =
               Enum.find(result.observed.pipeline_steps["endpoint"], &(&1.id == "audit"))

      assert token.id == "token"
      refute Map.has_key?(token, :error) and is_binary(token.error)
      refute_received {:called, _}
    end

    test "a call inside an Async with no answer stays under the step; the test passes",
         %{tenant: t, client: user} do
      async = %{
        "id" => "audit",
        "type" => "async",
        "settings" => %{"inputs" => []},
        "steps" => [token_step(user)]
      }

      endpoint = pipeline("endpoint", %{before: [async, set_header("after", "X-After", "yes")]})
      result = run(test_case(%{calls: []}), [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-After"] == "yes"

      assert %{summary: %{run_error: %{type: "no_stub"}}} =
               Enum.find(result.observed.pipeline_steps["endpoint"], &(&1.id == "audit"))

      refute_received {:called, _}
    end

    # A Request step that is the whole Implementation writes the response
    # through its To rows: its settings are prepared with the place's
    # `answer` direction, so the stub replays against the step as it runs,
    # not against bare settings a request step is refused for.
    test "a step whose To rows write the response is answered from its stub",
         %{tenant: t, client: user} do
      file = %{
        "id" => "file",
        "plugin" => "request",
        "settings" => %{
          "url" => "https://files.example/stream",
          "method" => "GET",
          "as_client_id" => user.id,
          "targets" => [
            %{"output" => "body", "to" => %{"in" => "response_body"}},
            %{"output" => "status", "to" => %{"in" => "response_status"}},
            %{
              "output" => "headers",
              "key" => "content-type",
              "to" => %{"in" => "response_headers", "name" => "Content-Type"}
            }
          ]
        }
      }

      endpoint = pipeline("endpoint", %{implementation: [file]})

      stub =
        "file"
        |> call_stub(0, "PDF-BYTES")
        |> Map.merge(%{
          method: "GET",
          url: "https://files.example/stream",
          status_code: 201,
          response_headers: %{"content-type" => "application/pdf"}
        })

      result = run(test_case(%{upstream: nil, calls: [stub]}), [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.response.status == 201
      assert result.observed.response.body == "PDF-BYTES"
      assert result.observed.response.headers["Content-Type"] == "application/pdf"
      refute_received {:called, _}
    end

    test "stubs with a gap in their ordinals are refused, naming the missing call",
         %{tenant: t, client: user} do
      endpoint = pipeline("endpoint", %{before: [token_step(user)]})

      test =
        test_case(%{
          calls: [call_stub("token", 0, ~s({"a":1})), call_stub("token", 2, ~s({"a":3}))]
        })

      assert %{outcome: :error, detail: %{reason: :no_stub_for_call, ordinal: 1}} =
               run(test, [endpoint], t)
    end

    test "a call with no stub left fails no_stub, naming the step",
         %{tenant: t, client: user} do
      endpoint = pipeline("endpoint", %{before: [token_step(user)]})
      result = run(test_case(), [endpoint], t)

      assert result.outcome == :error
      assert result.detail.reason == :no_stub_for_call
      assert result.detail.step_id == "token"
      refute_received {:called, _}
    end
  end

  # ── answers the step does not take ─────────────────────────────────────

  describe "a stub whose status the step does not take" do
    @retry %{"max_attempts" => 2, "delay_ms" => 5000, "on" => ["4xx", "5xx"]}

    defp with_settings(step, settings),
      do: Map.update!(step, "settings", &Map.merge(&1, settings))

    defp answered(step_id, ordinal, status, body),
      do: step_id |> call_stub(ordinal, body) |> Map.put(:status_code, status)

    # Every outcome of step `id`, a container's steps included, in run order.
    defp outcomes_of(result, id) do
      result.observed.pipeline_steps["endpoint"]
      |> nested_outcomes()
      |> Enum.filter(&(&1.id == id))
    end

    defp nested_outcomes(outcomes) do
      Enum.flat_map(List.wrap(outcomes), fn
        %{} = outcome -> [outcome | nested_outcomes(Map.get(outcome, :calls))]
        _other -> []
      end)
    end

    defp caught(steps, catch_steps),
      do: %{
        "id" => "guard",
        "type" => "try",
        "steps" => steps,
        "catches" => [%{"steps" => catch_steps, "then" => "continue"}]
      }

    test "500 then 200 with two attempts succeeds on the second stub",
         %{tenant: t, client: user} do
      endpoint =
        pipeline("endpoint", %{
          before: [
            with_settings(token_step(user), %{"retry" => @retry}),
            set_header("auth", "Authorization", "Bearer ${var.token.access_token}")
          ]
        })

      test =
        test_case(%{
          calls: [
            answered("token", 0, 500, ~s({"error":"down"})),
            answered("token", 1, 200, ~s({"access_token":"t2"}))
          ]
        })

      started = System.monotonic_time(:millisecond)
      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      # The retry's five seconds are not waited out.
      assert System.monotonic_time(:millisecond) - started < 4000
      assert result.observed.upstream_request.headers["Authorization"] == "Bearer t2"

      assert [%{outcome: :applied, summary: summary}] = outcomes_of(result, "token")
      assert summary.attempts == 2
      assert [%{attempt: 1, status: 500}, %{attempt: 2, status: 200}] = summary.calls

      # A retry is the step's one call, and its attempts can be asserted.
      config = %{"pipeline_id" => "endpoint", "step_id" => "token"}
      response = %{pipeline_steps: result.observed.pipeline_steps}
      assert StepRuns.calls(config, response) == 1

      assert {:ok, _} =
               StepSummaryAssertion.evaluate(
                 Map.merge(config, %{
                   "field" => "attempts",
                   "operator" => "equals",
                   "value" => "2"
                 }),
                 nil,
                 response
               )

      refute_received {:called, _}
    end

    test "409, 409, 200 with two attempts fails on the second 409, its body kept",
         %{tenant: t, client: user} do
      endpoint =
        pipeline("endpoint", %{
          before: [
            caught(
              [with_settings(token_step(user), %{"retry" => @retry})],
              [
                set_header("why", "X-Reason", "${error.response.body.reason}"),
                set_header("what", "X-Status", "${error.status}")
              ]
            )
          ]
        })

      test =
        test_case(%{
          calls: [
            answered("token", 0, 409, ~s({"reason":"first"})),
            answered("token", 1, 409, ~s({"reason":"second"})),
            answered("token", 2, 200, ~s({"access_token":"unused"}))
          ]
        })

      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-Reason"] == "second"
      assert result.observed.upstream_request.headers["X-Status"] == "409"

      assert [%{outcome: :failed, error_type: "http_status", summary: summary}] =
               outcomes_of(result, "token")

      assert summary.attempts == 2
      assert [%{attempt: 1, status: 409}, %{attempt: 2, status: 409}] = summary.calls
    end

    test "409 with no retry fails, and a catch reads the answer's body",
         %{tenant: t, client: user} do
      endpoint =
        pipeline("endpoint", %{
          before: [
            caught(
              [token_step(user)],
              [set_header("why", "X-Reason", "${error.response.body.reason}")]
            )
          ]
        })

      test = test_case(%{calls: [answered("token", 0, 409, ~s({"reason":"taken"}))]})
      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-Reason"] == "taken"

      assert [%{outcome: :failed, error_type: "http_status", summary: %{attempts: 1}}] =
               outcomes_of(result, "token")
    end

    test "409 with a retry on 5xx alone fails with no second attempt",
         %{tenant: t, client: user} do
      step = with_settings(token_step(user), %{"retry" => %{@retry | "on" => ["5xx"]}})
      endpoint = pipeline("endpoint", %{before: [step]})

      test =
        test_case(%{
          calls: [
            answered("token", 0, 409, ~s({"reason":"taken"})),
            answered("token", 1, 200, ~s({"access_token":"unused"}))
          ]
        })

      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request == nil

      assert [%{outcome: :failed, error_type: "http_status", summary: summary}] =
               outcomes_of(result, "token")

      assert summary.attempts == 1
      assert [%{attempt: 1, status: 409}] = summary.calls
    end

    test "409 among the step's success statuses succeeds", %{tenant: t, client: user} do
      endpoint =
        pipeline("endpoint", %{
          before: [
            with_settings(token_step(user), %{"success_statuses" => ["2xx", "409"]}),
            set_header("why", "X-Reason", "${var.token.reason}")
          ]
        })

      test = test_case(%{calls: [answered("token", 0, 409, ~s({"reason":"taken"}))]})
      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-Reason"] == "taken"
      assert [%{outcome: :applied, summary: %{attempts: 1}}] = outcomes_of(result, "token")
    end

    test "500 with one stub and two attempts has no answer for call 2",
         %{tenant: t, client: user} do
      step = with_settings(token_step(user), %{"retry" => @retry})
      endpoint = pipeline("endpoint", %{before: [step]})
      test = test_case(%{calls: [answered("token", 0, 500, ~s({"error":"down"}))]})

      result = run(test, [endpoint], t)

      assert result.outcome == :error
      assert result.detail.reason == :no_stub_for_call
      assert result.detail.step_id == "token"
      assert result.detail.message =~ "call 2 of step token"
      refute_received {:called, _}
    end

    # A live step that authorizes renews its token after a 401 and calls
    # once more, a fresh round of its retry: the next stub is that call.
    test "401 to a step that authorizes takes the next stub as the renewed call",
         %{tenant: t, client: user} do
      endpoint =
        pipeline("endpoint", %{
          before: [
            with_settings(token_step(user), %{"authorize" => true}),
            set_header("auth", "Authorization", "Bearer ${var.token.access_token}")
          ]
        })

      test =
        test_case(%{
          calls: [
            answered("token", 0, 401, ~s({"error":"expired"})),
            answered("token", 1, 200, ~s({"access_token":"t3"}))
          ]
        })

      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["Authorization"] == "Bearer t3"

      assert [%{outcome: :applied, summary: summary}] = outcomes_of(result, "token")
      assert summary.attempts == 2
      assert [%{attempt: 1, status: 401}, %{attempt: 2, status: 200}] = summary.calls
      refute_received {:called, _}
    end

    test "401 to the renewed call fails the step, and the token is renewed once",
         %{tenant: t, client: user} do
      step = with_settings(token_step(user), %{"authorize" => true})
      endpoint = pipeline("endpoint", %{before: [step]})

      test =
        test_case(%{
          calls: [
            answered("token", 0, 401, ~s({"error":"expired"})),
            answered("token", 1, 401, ~s({"error":"revoked"})),
            answered("token", 2, 200, ~s({"access_token":"unused"}))
          ]
        })

      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)

      assert [%{outcome: :failed, error_type: "http_status", summary: summary}] =
               outcomes_of(result, "token")

      assert summary.attempts == 2
      assert [%{attempt: 1, status: 401}, %{attempt: 2, status: 401}] = summary.calls
    end

    test "401 to a step that does not authorize fails with no second call",
         %{tenant: t, client: user} do
      endpoint = pipeline("endpoint", %{before: [token_step(user)]})

      test =
        test_case(%{
          calls: [
            answered("token", 0, 401, ~s({"error":"expired"})),
            answered("token", 1, 200, ~s({"access_token":"unused"}))
          ]
        })

      result = run(test, [endpoint], t)

      assert [%{outcome: :failed, error_type: "http_status", summary: %{attempts: 1}}] =
               outcomes_of(result, "token")
    end

    defp tenant_with_client(attrs) do
      tenant = TestHelpers.create_tenant(attrs)

      client =
        TestHelpers.create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      {tenant, client}
    end

    test "the failure's body is cut at the tenant's error body cap, as a live one is" do
      {tenant, user} = tenant_with_client(%{body_inspect_max_bytes: 65_536})

      endpoint =
        pipeline("endpoint", %{
          before: [
            caught(
              [token_step(user)],
              [set_header("cut", "X-Cut", "${error.response.body_truncated}")]
            )
          ]
        })

      long = ~s({"reason":"taken","pad":") <> String.duplicate("x", 70_000) <> ~s("})
      test = test_case(%{calls: [answered("token", 0, 409, long)]})
      result = run(test, [endpoint], tenant.id)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-Cut"] == "true"
    end

    test "the failure holds the answer as the tenant's recording would keep it" do
      {tenant, user} = tenant_with_client(%{})

      tenant =
        TestHelpers.update_tenant_and_sync(tenant, %{
          redaction_enabled: true,
          redact_headers: ["x-secret"]
        })

      endpoint =
        pipeline("endpoint", %{
          before: [
            caught(
              [token_step(user)],
              [
                set_header("leak", "X-Leak", "${error.response.headers.x-secret}"),
                set_header("why", "X-Reason", "${error.response.body.reason}")
              ]
            )
          ]
        })

      stub =
        "token"
        |> answered(0, 409, ~s({"reason":"taken"}))
        |> Map.put(:response_headers, %{
          "content-type" => "application/json",
          "x-secret" => "s3cret"
        })

      result = run(test_case(%{calls: [stub]}), [endpoint], tenant.id)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-Leak"] == DataRedactor.redacted_value()
      assert result.observed.upstream_request.headers["X-Reason"] == "taken"
    end

    test "a For each whose first item retries gives the second item the next stub",
         %{tenant: t, client: user} do
      loop = %{
        "id" => "loop",
        "type" => "for_each",
        "steps" => [
          with_settings(token_step(user), %{"retry" => @retry}),
          %{
            "id" => "done",
            "plugin" => "return",
            "settings" => %{"value" => "${var.token.access_token}"}
          }
        ],
        "settings" => %{
          "each" => %{"in" => "request_body", "path" => "$.items"},
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
        }
      }

      endpoint = pipeline("endpoint", %{before: [loop]})

      input =
        Map.merge(input(), %{
          method: "POST",
          headers: %{"content-type" => "application/json"},
          body: ~s({"items":[1,2]})
        })

      test =
        test_case(%{
          input: input,
          calls: [
            answered("token", 0, 500, ~s({"error":"down"})),
            answered("token", 1, 200, ~s({"access_token":"first"})),
            answered("token", 2, 200, ~s({"access_token":"second"}))
          ]
        })

      result = run(test, [endpoint], t)

      assert result.outcome == :passed, inspect(result.detail)

      assert [%{outcome: :applied, summary: first}, %{outcome: :applied, summary: second}] =
               outcomes_of(result, "token")

      assert {first.attempts, second.attempts} == {2, 1}
      assert first.saved_output.record["response"]["body"]["text"] =~ "first"
      assert second.saved_output.record["response"]["body"]["text"] =~ "second"
      refute_received {:called, _}
    end
  end

  # ── the private store ──────────────────────────────────────────────────

  describe "the store" do
    defp counter,
      do: %{
        "id" => "count",
        "plugin" => "store",
        "settings" => %{
          "operation" => "update",
          "store" => "counters",
          "key" => "hits",
          "mode" => "increment",
          "by" => 1,
          "create_if_missing" => true
        }
      }

    test "the seed is read, the writes are observed, the tenant's store is untouched",
         %{tenant: t} do
      :ok = Store.put(t, {:named, "counters"}, "hits", 7)

      test = test_case(%{seed: [%{store: "counters", key: "hits", value: 99, age_ms: 0}]})
      result = run(test, [pipeline("endpoint", %{before: [counter()]})], t)

      assert result.outcome == :passed, inspect(result.detail)

      assert [%{store: "counters", key: "hits", value: 100, deleted: false}] =
               result.observed.store_writes

      assert {:ok, 7, _meta} = Store.get(t, {:named, "counters"}, "hits")
    end

    test "a wrapper's write is read by the pipeline it wraps", %{tenant: t} do
      wrapper =
        pipeline("wrapper", %{
          priority: 10,
          before: [
            %{
              "id" => "mark",
              "plugin" => "store",
              "settings" => %{"operation" => "put", "store" => "s", "key" => "k", "value" => "w"}
            }
          ],
          implementation: [%{"id" => "next", "type" => "continue"}]
        })

      endpoint =
        pipeline("endpoint", %{
          before: [
            %{
              "id" => "read",
              "plugin" => "store",
              "settings" => %{
                "operation" => "get",
                "store" => "s",
                "key" => "k",
                "target" => %{"in" => "vars", "name" => "read"}
              }
            },
            set_header("seen", "X-Seen", "${var.read}")
          ]
        })

      result = run(test_case(), [wrapper, endpoint], t)

      assert result.observed.upstream_request.headers["X-Seen"] == "w"
    end
  end

  test "a secret a step adds stays its reference", %{tenant: t} do
    create_variable(t, "E067_KEY", "s3cr3t-value", secret: true)

    endpoint =
      pipeline("endpoint", %{before: [set_header("key", "X-Api-Key", "{{secret.E067_KEY}}")]})

    result = run(test_case(), [endpoint], t)
    shown = inspect(result)

    refute shown =~ "s3cr3t-value"
    refute shown =~ ~r/\{\{secret\.E067_KEY\.[A-Za-z0-9_-]+\}\}/
    assert result.observed.upstream_request.headers["X-Api-Key"] =~ "{{secret.E067_KEY}}"

    # The run compares the reference too, not the value stamped with the
    # run's own token: a test saved with the header passes again.
    assert snapshot_then_run(test_case(), [endpoint], [endpoint], t).outcome == :passed
  end

  test "a body a step rewrote goes on with its own length, as the codecs re-frame it",
       %{tenant: t} do
    body = ~s({"partNo": "100000001D", "stock": 3})

    stub =
      upstream(body)
      |> Map.update!(:response_headers, &Map.put(&1, "content-length", "#{byte_size(body)}"))

    rename = %{
      "id" => "rename",
      "plugin" => "transform",
      "settings" => %{
        "actions" => [%{"action" => "json_rename", "field" => "partNo", "to" => "PartNo"}]
      }
    }

    result = run(test_case(%{upstream: stub}), [pipeline("endpoint", %{after: [rename]})], t)
    response = result.observed.response

    assert response.body =~ "PartNo"
    assert response.headers["content-length"] == "#{byte_size(response.body)}"
  end

  describe "a header a body-phase step writes" do
    defp posted_order(test),
      do:
        update_in(test.input, fn input ->
          %{
            input
            | method: "POST",
              headers: %{"accept" => "application/json", "content-type" => "application/json"},
              body: ~s({"total": 12000})
          }
        end)

    defp body_script(id, source, target),
      do: %{
        "id" => id,
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => source, "target" => target}
      }

    test "a before Script that reads the request body sets a request header the upstream gets",
         %{tenant: t} do
      script =
        body_script("review", "return tostring(#req.body)", %{
          "in" => "request_headers",
          "name" => "X-Review"
        })

      result = run(posted_order(test_case()), [pipeline("endpoint", %{before: [script]})], t)
      sent = result.observed.upstream_request

      assert result.outcome == :passed, inspect(result.detail)
      assert sent.headers["X-Review"] == "16"
      # The body went on as it came: the head is not re-framed.
      assert sent.body == ~s({"total": 12000})
      refute Map.has_key?(sent.headers, "content-length")
    end

    test "a Set row from the request body adds a request header and changes another",
         %{tenant: t} do
      set = %{
        "id" => "total",
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{
              "to" => %{"in" => "request_headers", "name" => "X-Total"},
              "from" => %{"in" => "request_body", "path" => "total"}
            },
            %{"to" => %{"in" => "request_headers", "name" => "Accept"}, "value" => "text/plain"}
          ]
        }
      }

      result = run(posted_order(test_case()), [pipeline("endpoint", %{before: [set]})], t)
      headers = result.observed.upstream_request.headers

      assert result.outcome == :passed, inspect(result.detail)
      assert headers["X-Total"] == "12000"
      # The header the request came with is changed, under one name.
      assert for({name, value} <- headers, String.downcase(name) == "accept", do: value) ==
               ["text/plain"]
    end

    test "a body step that rewrites the body and writes a header: both go on, re-framed",
         %{tenant: t} do
      rename = %{
        "id" => "rename",
        "plugin" => "transform",
        "settings" => %{
          "actions" => [%{"action" => "json_rename", "field" => "total", "to" => "Total"}]
        }
      }

      script =
        body_script("review", "return tostring(#req.body)", %{
          "in" => "request_headers",
          "name" => "X-Review"
        })

      test =
        update_in(posted_order(test_case()).input.headers, &Map.put(&1, "content-length", "16"))

      result = run(test, [pipeline("endpoint", %{before: [script, rename]})], t)
      sent = result.observed.upstream_request

      assert result.outcome == :passed, inspect(result.detail)
      assert sent.body =~ "Total"
      assert sent.headers["X-Review"] == "16"
      assert sent.headers["content-length"] == "#{byte_size(sent.body)}"
    end

    test "an after Script that reads the response body sets a response header", %{tenant: t} do
      script =
        body_script("len", "return tostring(#res.body)", %{
          "in" => "response_headers",
          "name" => "X-Len"
        })

      body = ~s({"a":1})
      stub = Map.update!(upstream(body), :response_headers, &Map.put(&1, "content-length", "7"))

      result = run(test_case(%{upstream: stub}), [pipeline("endpoint", %{after: [script]})], t)
      response = result.observed.response

      assert result.outcome == :passed, inspect(result.detail)
      assert response.headers["X-Len"] == "7"
      assert response.headers["content-type"] == "application/json"
      assert response.body == body
      assert response.headers["content-length"] == "7"
    end
  end

  test "a Call step runs the callee the test was given, not a saved one", %{tenant: t} do
    callee =
      pipeline("callee", %{
        host_pattern: "",
        parameters: [],
        implementation: [
          %{
            "id" => "say",
            "plugin" => "return",
            "settings" => %{"value" => "from the given callee"}
          }
        ]
      })

    endpoint =
      pipeline("endpoint", %{
        before: [
          %{
            "id" => "call",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => "callee",
              "inputs" => [],
              "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "said"}}]
            }
          },
          set_header("said", "X-Said", "${var.said}")
        ]
      })

    result = run(test_case(), [endpoint, callee], t)

    assert result.outcome == :passed, inspect(result.detail)
    assert result.observed.upstream_request.headers["X-Said"] == "from the given callee"
  end

  describe "a call test" do
    defp helper(steps, attrs \\ %{}) do
      pipeline(
        "helper",
        Map.merge(
          %{
            private: true,
            host_pattern: "*",
            parameters: [%{"name" => "item_number", "type" => "text", "required" => true}],
            implementation: steps
          },
          attrs
        )
      )
    end

    defp call_test(inputs, attrs \\ %{}),
      do:
        Map.merge(
          %{
            owner_id: "helper",
            input: %{
              kind: "call",
              method: "GET",
              url: "http://call.invalid/",
              headers: %{},
              body: nil,
              inputs: inputs,
              context: %{}
            },
            upstream: nil,
            calls: [],
            seed: []
          },
          attrs
        )

    defp returning(template),
      do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

    test "runs the owner as a call, observing what it returns", %{tenant: t} do
      pipelines = [helper([returning(~s({"part":"${input.item_number}"}))])]
      result = run(call_test(%{"item_number" => "42"}), pipelines, t)

      assert result.outcome == :passed, inspect(result.detail)
      assert %{outcome: :returned, result: %{"part" => "42"}, error: nil} = result.observed.call
      assert result.observed.answered_by == nil
      assert [%{id: "return"}] = result.observed.steps
      assert [%{id: "return"} | _] = result.observed.pipeline_steps["helper"]
    end

    # The owner's own stubs are read off the owner the run prepared for its
    # caller (`TestRun`'s `call_owner/2`), not off a second preparation.
    test "a Request step of the owner is answered from its stub; nothing is sent",
         %{tenant: t, client: user} do
      pipelines = [helper([token_step(user), returning("${var.token.access_token}")])]
      stub = "token" |> call_stub(0, ~s({"access_token":"t1"})) |> Map.put(:pipeline_id, "helper")

      result = run(call_test(%{"item_number" => "1"}, %{calls: [stub]}), pipelines, t)

      assert result.outcome == :passed, inspect(result.detail)
      assert %{outcome: :returned, result: "t1"} = result.observed.call
      refute_received {:called, _}
    end

    test "a call that returns nothing returned nil, not the harness's error answer", %{
      tenant: t
    } do
      # A Set that writes a variable produces no output, so the call returns
      # nothing and the harness's To row has nothing to write.
      set = %{
        "id" => "keep",
        "plugin" => "set",
        "settings" => %{
          "rows" => [%{"value" => "x", "to" => %{"in" => "vars", "name" => "kept"}}]
        }
      }

      result = run(call_test(%{"item_number" => "1"}), [helper([set])], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert %{outcome: :returned, result: nil, error: nil} = result.observed.call
    end

    # A callee's Implementation is on the caller's request side in a call, so
    # a Script there writes the request body and runs in its body phase.
    defp script_returning(value),
      do: %{
        "id" => "greet",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => ~s(return "#{value}")}
      }

    defp posted(test),
      do:
        update_in(test.input, fn input ->
          %{input | method: "POST", headers: %{"content-type" => "text/plain"}, body: "x=1"}
        end)

    test "a body-phase Script of the pipeline runs in the call and is its result", %{tenant: t} do
      # The harness carries the pipeline (a draft or a test's own need not
      # be stored): the phases it asks for are read from that one.
      result =
        run(posted(call_test(%{"item_number" => "1"})), [helper([script_returning("hi")])], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert %{outcome: :returned, result: "hi"} = result.observed.call
    end

    test "a Call step to a stored pipeline runs its body-phase steps", %{tenant: t} do
      # The callee as the tenant's cache holds it: the caller's request side
      # asks for the body phase because the call's own steps do, read from
      # the nodes a call runs, not from the callee's own flow.
      callee = helper([script_returning("hi")]) |> Map.put(:tenant_id, t)
      :ets.insert(:pipelines_cache, {{t, :pipelines}, [callee]})
      on_exit(fn -> :ets.delete(:pipelines_cache, {t, :pipelines}) end)

      caller =
        pipeline("caller", %{
          implementation: [
            %{
              "id" => "callit",
              "plugin" => "call",
              "settings" => %{
                "pipeline_id" => "helper",
                "inputs" => [%{"name" => "item_number", "value" => "1"}],
                "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
              }
            }
          ]
        })

      test =
        test_case()
        |> Map.put(:owner_id, "caller")
        |> update_in([:input], fn input ->
          %{input | method: "POST", headers: %{"content-type" => "text/plain"}, body: "x=1"}
        end)

      result = run(test, [caller, callee], t)

      assert result.observed.response.status == 200, inspect(result.observed.response)
      assert result.observed.response.body == "hi"
    end

    test "a Call step to one of the run's own pipelines runs its body-phase steps",
         %{tenant: t} do
      # The callee only among the run's pipelines (`:pipeline_call_targets`,
      # as a release preview's candidates are), not in the tenant's cache:
      # the phase checks find it there too, so the request side asks for
      # the body phase and the call answers.
      :ets.insert(:pipelines_cache, {{t, :pipelines}, []})
      on_exit(fn -> :ets.delete(:pipelines_cache, {t, :pipelines}) end)

      callee = helper([script_returning("hi")]) |> Map.put(:tenant_id, t)

      caller =
        pipeline("caller", %{
          implementation: [
            %{
              "id" => "callit",
              "plugin" => "call",
              "settings" => %{
                "pipeline_id" => "helper",
                "inputs" => [%{"name" => "item_number", "value" => "1"}],
                "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
              }
            }
          ]
        })

      test =
        test_case()
        |> Map.put(:owner_id, "caller")
        |> update_in([:input], fn input ->
          %{input | method: "POST", headers: %{"content-type" => "text/plain"}, body: "x=1"}
        end)

      result = run(test, [caller, callee], t)

      assert result.observed.response.status == 200, inspect(result.observed.response)
      assert result.observed.response.body == "hi"
    end

    test "a missing required input is the call's failure, observed", %{tenant: t} do
      result = run(call_test(%{}), [helper([returning("x")])], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert %{outcome: :failed, error: %{type: "input_error"}} = result.observed.call
    end

    test "a Respond in the call is its answer", %{tenant: t} do
      respond = %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 418, "body" => "teapot"}
      }

      result = run(call_test(%{"item_number" => "1"}), [helper([respond])], t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.call.outcome == :answered
      assert result.observed.response.status == 418
    end

    test "the request as the call left it is the request it checks", %{tenant: t} do
      pipelines = [helper([set_header("tag", "X-Part", "${input.item_number}"), returning("ok")])]
      result = run(call_test(%{"item_number" => "7"}), pipelines, t)

      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["X-Part"] == "7"
    end

    test "a request test of a private pipeline is refused, as no request matches it",
         %{tenant: t} do
      test = call_test(%{"item_number" => "1"}) |> put_in([:input, :kind], "request")
      result = run(test, [helper([returning("x")])], t)

      assert result.outcome == :error
      assert result.detail.message =~ "is private"
    end

    test "a snapshot holds the outcome, the result and only what the call changed",
         %{tenant: t} do
      pipelines = [
        helper([
          set_header("tag", "X-Part", "${input.item_number}"),
          returning(~s({"part":"${input.item_number}"}))
        ])
      ]

      test = call_test(%{"item_number" => "7"}, %{input: given_headers(%{"Accept" => "*/*"})})
      first = run(test, pipelines, t)
      snapshot = Compare.snapshot(first.observed)

      assert [
               %{"type" => "call_outcome", "value" => "returned"},
               %{"type" => "call_result", "value" => ~s({"part":"7"}), "normalize_json" => true},
               %{"type" => "request_header", "header_name" => "x-part", "value" => "7"}
             ] = snapshot["assertions"]

      again = run(Map.put(test, :expectations, snapshot), pipelines, t)
      assert again.outcome == :passed, inspect(again.detail)

      changed = run(Map.put(test, :expectations, snapshot), [helper([returning("{}")])], t)
      assert changed.outcome == :failed

      assert changed.detail.failed |> Enum.map(& &1.type) |> Enum.sort() ==
               ~w(call_result request_header)
    end

    test "a URL the call left alone gives no request_url row, however it was spelled",
         %{tenant: t} do
      pipelines = [helper([returning("ok")])]

      for url <- [
            "https://call.invalid:443/a?b=1",
            "https://call.invalid",
            "http://call.invalid:80/"
          ] do
        test = call_test(%{"item_number" => "7"}) |> put_in([:input, :url], url)
        snapshot = Compare.snapshot(run(test, pipelines, t).observed)

        refute Enum.any?(snapshot["assertions"], &(&1["type"] == "request_url")), url
      end
    end

    test "a port that is not the scheme's own stays on the URL the call forwards",
         %{tenant: t} do
      test =
        call_test(%{"item_number" => "7"}) |> put_in([:input, :url], "https://call.invalid:80/a")

      result = run(test, [helper([returning("ok")])], t)

      assert result.observed.upstream_request.url == "https://call.invalid:80/a"
    end

    test "a header the call removed is snapshotted as absent", %{tenant: t} do
      remove = %{
        "id" => "strip",
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "remove" => ["Authorization"]}]}
      }

      test =
        call_test(%{"item_number" => "7"}, %{
          input: given_headers(%{"Authorization" => "Bearer t", "Accept" => "*/*"})
        })

      pipelines = [helper([remove, returning("ok")])]
      snapshot = Compare.snapshot(run(test, pipelines, t).observed)

      assert [%{"header_name" => "authorization", "operator" => "absent"}] =
               Enum.filter(snapshot["assertions"], &(&1["type"] == "request_header"))

      changed = run(Map.put(test, :expectations, snapshot), [helper([returning("ok")])], t)
      assert changed.outcome == :failed
      assert [%{type: "request_header"}] = changed.detail.failed
    end

    test "a failed call's snapshot expects the failure and its type", %{tenant: t} do
      test = call_test(%{})
      first = run(test, [helper([returning("x")])], t)

      assert [%{"type" => "call_outcome", "value" => "failed", "error_type" => "input_error"}] =
               Compare.snapshot(first.observed)["assertions"]

      fixed =
        test
        |> put_in([:input, :inputs], %{"item_number" => "1"})
        |> Map.put(:expectations, Compare.snapshot(first.observed))

      result = run(fixed, [helper([returning("x")])], t)

      assert result.outcome == :failed
      assert [%{type: "call_outcome", actual: "returned"}] = result.detail.failed
    end
  end

  defp given_headers(headers),
    do: %{
      kind: "call",
      method: "GET",
      url: "http://call.invalid/",
      headers: headers,
      body: nil,
      inputs: %{"item_number" => "7"},
      context: %{}
    }

  test "a run records nothing and leaves the tenant's store as it was (SC-003)",
       %{tenant: t, client: user} do
    :ok = Store.put(t, {:named, "counters"}, "hits", 7)
    {:ok, 7, _meta} = Store.get(t, {:named, "counters"}, "hits")
    stores_before = {Store.list_stores(t), Store.tenant_stats(t)}
    rows_before = {rows("http_exchanges", t), rows("pipeline_executions", t)}

    endpoint = pipeline("endpoint", %{before: [token_step(user), counter()]})
    test = test_case(%{calls: [call_stub("token", 0, ~s({"access_token":"t1"}))]})
    assert run(test, [endpoint], t).outcome == :passed

    assert {Store.list_stores(t), Store.tenant_stats(t)} == stores_before
    assert {rows("http_exchanges", t), rows("pipeline_executions", t)} == rows_before
    refute_received {:called, _}
  end

  defp rows(table, tenant) do
    import Ecto.Query
    {:ok, id} = Ecto.UUID.dump(tenant)
    Alternera.Repo.aggregate(from(r in table, where: r.tenant_id == ^id), :count)
  end

  test "a step failure logs at debug, whatever the pipeline's level (R5)", %{tenant: t} do
    loud =
      pipeline("endpoint", %{
        failure_log_level: "error",
        before: [
          %{
            "id" => "refuse",
            "plugin" => "fail",
            "settings" => %{"type" => "bad_request", "message" => "no", "status" => 400}
          }
        ]
      })

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        assert run(test_case(), [loud], t).observed.response.status == 400
      end)

    refute log =~ "failed in"
  end

  test "a run stopped at its cap is an error, and its private store is dropped", %{tenant: t} do
    result =
      TestRun.run(test_case(), [pipeline("endpoint", %{before: [counter()]})],
        tenant_id: t,
        timeout_ms: 0
      )

    assert %{outcome: :error, detail: %{reason: :timeout}} = result

    scopes =
      for {{tenant, _ref}, _, _, _, _, _, _, _} <-
            :ets.tab2list(Table.stats()),
          is_binary(tenant) and String.starts_with?(tenant, t <> "#run-"),
          do: tenant

    assert scopes == []
  end

  test "the same test gives the same result every time (FR-030)", %{tenant: t} do
    pipelines = [
      pipeline("endpoint", %{before: [counter()], after: [set_header("tag", "X-Part", "1")]})
    ]

    first = run(test_case(), pipelines, t)

    for _ <- 1..100 do
      again = run(test_case(), pipelines, t)

      # The steps' outcomes, flat and by pipeline, carry their timings.
      assert Map.drop(again, [:duration_us, :timings])
             |> Map.update!(:observed, &Map.drop(&1, [:steps, :pipeline_steps])) ==
               Map.drop(first, [:duration_us, :timings])
               |> Map.update!(:observed, &Map.drop(&1, [:steps, :pipeline_steps]))
    end
  end

  test "a run says where its time went", %{tenant: t} do
    pipelines = [pipeline("endpoint", %{after: [set_header("tag", "X-Part", "1")]})]

    result = run(test_case(), pipelines, t)

    assert result.outcome == :passed

    assert %{
             setup_us: setup,
             match_us: match,
             prepare_us: prepare,
             request_us: request,
             request_body_us: request_body,
             response_us: response,
             collect_us: collect,
             assert_us: compare
           } = result.timings

    phases = [setup, match, prepare, request, request_body, response, collect, compare]
    assert Enum.all?(phases, &(is_integer(&1) and &1 >= 0))
    assert Enum.sum(phases) <= result.duration_us
  end
end
