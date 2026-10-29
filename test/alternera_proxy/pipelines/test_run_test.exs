defmodule AlterneraProxy.Pipelines.TestRunTest do
  @moduledoc """
  Spec 067 S2 (T011, contracts/run-result.md): a pipeline test runs its
  saved request through the tenant's pipelines as the cascade takes it,
  the upstream and every Request step's call answered from stubs, on a
  private store, and reports one of the outcomes of FR-029.

  async: false: the Request step's forward side is replaced through the
  application env, so a real call would reach the test (none may).
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Table
  alias AlterneraProxy.Pipelines.TestRun
  alias AlterneraProxy.Pipelines.TestRun.Compare
  alias AlterneraProxy.TestHelpers

  defmodule RefusingCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})
      {:error, :a_test_run_made_a_call}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, RefusingCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = TestHelpers.create_tenant()

    proxy_user =
      TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    %{tenant: tenant.id, proxy_user: proxy_user}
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
        implementation: [%{"id" => "up", "plugin" => "upstream"}],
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

  defp token_step(proxy_user),
    do: %{
      "id" => "token",
      "plugin" => "request",
      "settings" => %{
        "url" => "https://auth.example/token",
        "method" => "POST",
        "target" => %{"in" => "vars", "name" => "token"},
        "proxy_user_id" => proxy_user.id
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
          implementation: [%{"id" => "next", "plugin" => "continue"}],
          after: [set_header("wrapped", "X-Wrapped", value)]
        })
      end

      endpoint = pipeline("endpoint", %{})

      result =
        snapshot_then_run(test_case(), [wrapper.("1"), endpoint], [wrapper.("2"), endpoint], t)

      assert result.outcome == :failed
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
         %{tenant: t, proxy_user: user} do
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

    test "stubs with a gap in their ordinals are refused, naming the missing call",
         %{tenant: t, proxy_user: user} do
      endpoint = pipeline("endpoint", %{before: [token_step(user)]})

      test =
        test_case(%{
          calls: [call_stub("token", 0, ~s({"a":1})), call_stub("token", 2, ~s({"a":3}))]
        })

      assert %{outcome: :error, detail: %{reason: :no_stub_for_call, ordinal: 1}} =
               run(test, [endpoint], t)
    end

    test "a call with no stub left fails no_stub, naming the step",
         %{tenant: t, proxy_user: user} do
      endpoint = pipeline("endpoint", %{before: [token_step(user)]})
      result = run(test_case(), [endpoint], t)

      assert result.outcome == :error
      assert result.detail.reason == :no_stub_for_call
      assert result.detail.step_id == "token"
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
          implementation: [%{"id" => "next", "plugin" => "continue"}]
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

  test "a run records nothing and leaves the tenant's store as it was (SC-003)",
       %{tenant: t, proxy_user: user} do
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
    AlterneraProxy.Repo.aggregate(from(r in table, where: r.tenant_id == ^id), :count)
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
      assert Map.drop(again, [:duration_us])
             |> Map.update!(:observed, &Map.drop(&1, [:steps, :pipeline_steps])) ==
               Map.drop(first, [:duration_us])
               |> Map.update!(:observed, &Map.drop(&1, [:steps, :pipeline_steps]))
    end
  end
end
