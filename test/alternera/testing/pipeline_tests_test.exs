defmodule Alternera.Testing.PipelineTestsTest do
  @moduledoc """
  Spec 067 S3 (T025–T031): a pipeline test saved from a recorded exchange
  (input as the client sent it, stubs as the upstream and the calls
  answered), its snapshot taken from a run on the saved pipelines, the
  refusals, the redaction flags, the role a save needs, and the test going
  with its pipeline.
  """
  use Alternera.DataCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Importer
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestStub

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant, admin: member(tenant, "tenant_admin")}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, role)
    user
  end

  defp add_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "type" => "upstream"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp exchange(tenant, pipeline, attrs \\ %{}) do
    create_http_exchange(
      tenant,
      Map.merge(
        %{
          url: "http://parts.example/parts/1",
          direction: :reverse,
          request_headers: %{
            "accept" => "application/json",
            "alternera-test-create" => "pipeline"
          },
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id],
          response_headers: %{"content-type" => "application/json", "x-part" => "1"},
          original_response: %{"headers" => %{"content-type" => "application/json"}},
          response_storage_type: :inline_text,
          response_text_body: ~s({"partNo":"100000001D"}),
          response_body_size: 23
        },
        attrs
      )
    )
  end

  defp save(exchange, pipeline, user, tenant),
    do: PipelineTests.save_from_exchange(exchange.id, pipeline.id, user, tenant.id)

  describe "saving from an exchange" do
    test "keeps the client's request, the upstream's answer and a snapshot that passes",
         %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      ex = exchange(tenant, pipeline)

      assert {:ok, test} = save(ex, pipeline, admin, tenant)

      assert test.input["url"] == "http://parts.example/parts/1"
      refute Map.has_key?(test.input["headers"], "alternera-test-create")
      assert test.input["headers"]["accept"] == "application/json"

      # The answer as the upstream sent it: before the After step's header.
      assert [%{kind: :upstream} = stub] = test.stubs
      assert stub.response_headers == %{"content-type" => "application/json"}
      assert stub.response_text_body == ~s({"partNo":"100000001D"})

      assert %{"assertions" => [_ | _]} = test.expectations
      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)
    end

    # A pipeline created from an exchange recorded before it existed: its
    # connected exchange, which it never ran on.
    test "a pipeline that did not run on the exchange saves a request test of it",
         %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      ex = exchange(tenant, pipeline, %{applied_pipeline_ids: []})

      assert {:ok, test} = save(ex, pipeline, admin, tenant)

      assert test.input["url"] == "http://parts.example/parts/1"
      refute Map.has_key?(test.input, "kind")
      assert [%{kind: :upstream}] = test.stubs
      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)
    end

    test "a header the pipeline makes anew on every run is ignored, and the test passes",
         %{tenant: tenant, admin: admin} do
      # The exchange's request id, as a correlation header: new on every run.
      pipeline =
        add_pipeline(tenant, %{after: [set_header("tag", "X-Request-Id", "${request_id}")]})

      assert {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

      assert %{"headers" => %{"ignored" => [rule]}} = test.ignored_diff_patterns
      assert String.downcase(rule["name"]) == "x-request-id"
      assert rule["reason"] =~ "every run"
      assert rule["type"] == "response_header"
      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)
    end

    test "an every-run response header leaves the request header of that name checked",
         %{tenant: tenant, admin: admin} do
      pipeline =
        add_pipeline(tenant, %{
          before: [set_header("out", "X-Request-Id", "fixed")],
          after: [set_header("tag", "X-Request-Id", "${request_id}")]
        })

      assert {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

      assert %{"headers" => %{"ignored" => [%{"type" => "response_header"}]}} =
               test.ignored_diff_patterns

      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)

      changed =
        PipelineTests.tenant_pipelines(tenant.id)
        |> Enum.map(&Map.put(&1, :before, [set_header("out", "X-Request-Id", "changed")]))

      assert %{outcome: :failed} = PipelineTests.run(test, tenant.id, pipelines: changed)
    end

    test "a test whose runs agree gets no ignore rules", %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      assert {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)
      assert test.ignored_diff_patterns in [nil, %{}]
    end

    test "a later change to the pipeline fails the saved test", %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

      changed =
        PipelineTests.tenant_pipelines(tenant.id)
        |> Enum.map(&Map.put(&1, :after, [set_header("tag", "X-Part", "2")]))

      assert %{outcome: :failed} = PipelineTests.run(test, tenant.id, pipelines: changed)
    end

    test "takes every call a Request step made, from the execution and the child exchanges",
         %{tenant: tenant, admin: admin} do
      client =
        TestHelpers.create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      token = %{
        "id" => "token",
        "plugin" => "request",
        "settings" => %{
          "url" => "https://auth.example/token",
          "method" => "POST",
          "target" => %{"in" => "vars", "name" => "token"},
          "as_client_id" => client.id
        }
      }

      pipeline =
        add_pipeline(tenant, %{
          before: [token, set_header("auth", "Authorization", "Bearer ${var.token.access_token}")]
        })

      ex = exchange(tenant, pipeline)

      call =
        create_http_exchange(tenant, %{
          method: "POST",
          url: "https://auth.example/token",
          parent_exchange_id: ex.id,
          status_code: 200,
          response_headers: %{"content-type" => "application/json"},
          response_storage_type: :inline_text,
          response_text_body: ~s({"access_token":"t1"}),
          response_body_size: 20
        })

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: ex.id,
        summary: %{
          "steps" => [
            %{
              "id" => "token",
              "plugin" => "request",
              "summary" => %{"calls" => [%{"exchange_id" => call.id, "attempt" => 1}]}
            }
          ]
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert {:ok, test} = save(ex, pipeline, admin, tenant)

      assert [%{kind: :call, step_id: "token", ordinal: 0}] =
               Enum.filter(test.stubs, &(&1.kind == :call))

      result = PipelineTests.run(test, tenant.id)
      assert result.outcome == :passed
      assert result.observed.upstream_request.headers["Authorization"] == "Bearer t1"
    end

    # A test of a pipeline whose `token` step has `retry`, saved from an
    # exchange on which the step made `attempts`: `{status, body}` for an
    # attempt that was answered, nil for one that left no exchange.
    defp saved_with_attempts(tenant, admin, retry, attempts) do
      client =
        TestHelpers.create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      token = %{
        "id" => "token",
        "plugin" => "request",
        "settings" => %{
          "url" => "https://auth.example/token",
          "method" => "POST",
          "target" => %{"in" => "vars", "name" => "token"},
          "as_client_id" => client.id,
          "retry" => retry
        }
      }

      pipeline =
        add_pipeline(tenant, %{
          before: [token, set_header("auth", "Authorization", "Bearer ${var.token.access_token}")]
        })

      ex = exchange(tenant, pipeline)

      calls =
        attempts
        |> Enum.with_index(1)
        |> Enum.map(fn
          {nil, attempt} ->
            %{"exchange_id" => nil, "attempt" => attempt, "status" => nil}

          {{status, body}, attempt} ->
            call =
              create_http_exchange(tenant, %{
                method: "POST",
                url: "https://auth.example/token",
                parent_exchange_id: ex.id,
                status_code: status,
                response_headers: %{"content-type" => "application/json"},
                response_storage_type: :inline_text,
                response_text_body: body,
                response_body_size: byte_size(body)
              })

            %{"exchange_id" => call.id, "attempt" => attempt, "status" => status}
        end)

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: ex.id,
        summary: %{
          "steps" => [
            %{
              "id" => "token",
              "plugin" => "request",
              "summary" => %{"attempts" => length(calls), "calls" => calls}
            }
          ]
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert {:ok, test} = save(ex, pipeline, admin, tenant)
      test
    end

    defp call_stubs(test),
      do:
        test.stubs |> Enum.filter(&(&1.kind == :call)) |> Enum.map(&{&1.ordinal, &1.status_code})

    @retry_5xx %{"max_attempts" => 3, "delay_ms" => 5000, "on" => ["5xx"]}

    test "a step that retried keeps each attempt's answer, and the test replays the retry",
         %{tenant: tenant, admin: admin} do
      test =
        saved_with_attempts(tenant, admin, @retry_5xx, [
          {500, ~s({"error":"down"})},
          {200, ~s({"access_token":"t2"})}
        ])

      assert call_stubs(test) == [{0, 500}, {1, 200}]

      result = PipelineTests.run(test, tenant.id)
      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["Authorization"] == "Bearer t2"
    end

    @retry_locked %{
      "max_attempts" => 2,
      "on" => ["4xx", "5xx"],
      "when" => %{"path" => "$.error.code", "values" => ["LOCKED"]}
    }

    test "a retry on an error code is replayed from the answer's body",
         %{tenant: tenant, admin: admin} do
      test =
        saved_with_attempts(tenant, admin, @retry_locked, [
          {409, ~s({"error":{"code":"LOCKED"}})},
          {200, ~s({"access_token":"t2"})}
        ])

      result = PipelineTests.run(test, tenant.id)
      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request.headers["Authorization"] == "Bearer t2"
    end

    test "an answer with another error code takes no second answer",
         %{tenant: tenant, admin: admin} do
      test =
        saved_with_attempts(tenant, admin, @retry_locked, [{409, ~s({"error":{"code":"DENIED"}})}])

      assert call_stubs(test) == [{0, 409}]
      assert PipelineTests.run(test, tenant.id).observed.upstream_request == nil
    end

    # Live, a step stops retrying when its time left is shorter than the
    # retry's delay; a run takes a stub per attempt, so the answer it ended
    # on stands in for the attempts it had left.
    test "a retry the step's time cut short is filled out with its last answer",
         %{tenant: tenant, admin: admin} do
      test = saved_with_attempts(tenant, admin, @retry_5xx, [{500, ~s({"error":"down"})}])

      assert call_stubs(test) == [{0, 500}, {1, 500}, {2, 500}]

      result = PipelineTests.run(test, tenant.id)
      assert result.outcome == :passed, inspect(result.detail)
      assert result.observed.upstream_request == nil
    end

    test "an attempt that left no exchange leaves the last answer, filled out the same way",
         %{tenant: tenant, admin: admin} do
      test = saved_with_attempts(tenant, admin, @retry_5xx, [nil, {503, ~s({"error":"busy"})}])

      assert call_stubs(test) == [{0, 503}, {1, 503}, {2, 503}]
      assert PipelineTests.run(test, tenant.id).outcome == :passed
    end
  end

  describe "an Async step's run" do
    setup %{tenant: tenant} do
      client =
        TestHelpers.create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      notify = %{
        "id" => "notify",
        "plugin" => "request",
        "settings" => %{
          "url" => "https://audit.example/notify",
          "method" => "GET",
          "as_client_id" => client.id
        }
      }

      %{notify: notify}
    end

    # The run is an exchange of its own, a child of the starting one, and
    # its steps are recorded as an execution on it: of `run_pipeline`.
    defp record_async_run(tenant, pipeline, run_pipeline, async_summary) do
      ex = exchange(tenant, pipeline)

      run =
        create_http_exchange(tenant, %{
          url: "http://async.alternera/p/audit",
          parent_exchange_id: ex.id
        })

      call =
        create_http_exchange(tenant, %{
          url: "https://audit.example/notify",
          parent_exchange_id: run.id,
          status_code: 204
        })

      execution(tenant, pipeline, ex, [
        %{
          "id" => "audit",
          "plugin" => "async",
          "outcome" => "started",
          "summary" => Map.put(async_summary, "exchange_id", run.id)
        }
      ])

      execution(tenant, run_pipeline, run, [
        %{
          "id" => "notify",
          "plugin" => "request",
          "summary" => %{"calls" => [%{"exchange_id" => call.id, "attempt" => 1}]}
        }
      ])

      ex
    end

    defp execution(tenant, pipeline, exchange, steps) do
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        summary: %{"steps" => steps}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    test "takes the calls an inline Async's run made, under the holding pipeline",
         %{tenant: tenant, admin: admin, notify: notify} do
      async = %{"id" => "audit", "type" => "async", "settings" => %{}, "steps" => [notify]}
      pipeline = add_pipeline(tenant, %{before: [async]})
      ex = record_async_run(tenant, pipeline, pipeline, %{"inline" => true})

      assert {:ok, test} = save(ex, pipeline, admin, tenant)

      assert [%{kind: :call, step_id: "notify", ordinal: 0} = stub] =
               Enum.filter(test.stubs, &(&1.kind == :call))

      assert stub.pipeline_id == pipeline.id
      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)
    end

    test "takes the calls an Async's called pipeline made, under that pipeline",
         %{tenant: tenant, admin: admin, notify: notify} do
      callee = add_pipeline(tenant, %{private: true, implementation: [notify]})

      async = %{
        "id" => "audit",
        "type" => "async",
        "settings" => %{"pipeline_id" => callee.id}
      }

      pipeline = add_pipeline(tenant, %{before: [async]})
      ex = record_async_run(tenant, pipeline, callee, %{"pipeline_id" => callee.id})

      assert {:ok, test} = save(ex, pipeline, admin, tenant)

      assert [%{kind: :call, step_id: "notify", ordinal: 0} = stub] =
               Enum.filter(test.stubs, &(&1.kind == :call))

      assert stub.pipeline_id == callee.id
      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)
    end
  end

  describe "a body the recording kept only in part" do
    test "an answer is saved as the part kept, marked, with a note saying so",
         %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})

      ex =
        exchange(tenant, pipeline, %{
          response_is_truncated: true,
          response_text_body: ~s({"partNo":"5000),
          response_body_size: 210_000
        })

      assert {:ok, test} = save(ex, pipeline, admin, tenant)
      assert [stub] = test.stubs
      assert stub.response_is_truncated
      assert stub.response_text_body == ~s({"partNo":"5000)
      assert stub.response_body_size == 210_000
      refute test.input_body_is_truncated

      note = PipelineTestFromExchange.cut_note(test)
      assert note =~ "the upstream's answer (15 bytes of 205.1 KB)"
      assert note =~ "Large payload file storage"
    end

    test "a request body is saved as the part kept, marked on the test",
         %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})

      ex =
        exchange(tenant, pipeline, %{
          method: :post,
          request_storage_type: :inline_text,
          request_text_body: "abc",
          request_body_size: 90_000,
          request_is_truncated: true
        })

      assert {:ok, test} = save(ex, pipeline, admin, tenant)
      assert test.input["body"] == "abc"
      assert test.input_body_is_truncated
      assert test.input_body_size == 90_000
      assert PipelineTestFromExchange.cut_note(test) =~ "request body"

      unsized = %{test | input_body_size: nil}

      assert PipelineTestFromExchange.cut_note(unsized) =~
               "(3 bytes of an unknown size)"
    end

    test "a text request body cut inside a character keeps the whole characters",
         %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})
      # "é" is two bytes; the cut kept the first of the second one.
      kept = "aé" <> binary_part("é", 0, 1)

      ex =
        exchange(tenant, pipeline, %{
          method: :post,
          request_storage_type: :inline_binary,
          request_binary_body: kept,
          request_body_size: 90_000,
          request_is_truncated: true
        })

      assert {:ok, test} = save(ex, pipeline, admin, tenant)
      assert test.input["body"] == "aé"
      assert test.input_body_is_truncated
      assert test.input_body_size == 90_000
    end

    test "the note names each cut body: the request sent upstream, a call's request" do
      stub = fn kind, extra ->
        Map.merge(
          %{
            kind: kind,
            response_is_truncated: true,
            response_text_body: "ab",
            response_body_size: 4096,
            request_is_truncated: true,
            request_text_body: "abc",
            request_body_size: 2048
          },
          extra
        )
      end

      note =
        PipelineTestFromExchange.cut_note(%{
          input_body_is_truncated: true,
          input: %{"body" => "a"},
          input_body_size: 3072,
          stubs: [stub.(:upstream, %{}), stub.(:call, %{step_id: "lookup", ordinal: 0})]
        })

      assert note =~
               "kept only part of the request body (1 byte of 3.0 KB), " <>
                 "the upstream's answer (2 bytes of 4.0 KB), " <>
                 "the request body sent upstream (3 bytes of 2.0 KB), " <>
                 "the answer to call 1 of step lookup (2 bytes of 4.0 KB) and " <>
                 "the request body of call 1 of step lookup (3 bytes of 2.0 KB). "
    end

    test "a whole answer has no note", %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})
      assert {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)
      refute hd(test.stubs).response_is_truncated
      assert PipelineTestFromExchange.cut_note(test) == nil
    end
  end

  describe "saving a call test from a pipeline a step called" do
    setup %{tenant: tenant} do
      helper =
        add_pipeline(tenant, %{
          private: true,
          parameters: [%{"name" => "item_number", "type" => "text", "required" => true}],
          implementation: [
            %{
              "id" => "return",
              "plugin" => "return",
              "settings" => %{"value" => ~s({"part":"${input.item_number}"})}
            }
          ]
        })

      caller = add_pipeline(tenant, %{})
      ex = exchange(tenant, caller)

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: helper.id,
        exchange_id: ex.id,
        summary: %{
          "steps" => [%{"id" => "return", "plugin" => "return", "outcome" => "applied"}],
          "called_by" => %{
            "pipeline_id" => caller.id,
            "step_id" => "lookup",
            "path" => "implementation/0",
            "calls" => 3,
            "inputs" => %{"item_number" => "42"}
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      %{helper: helper, caller: caller, exchange: ex}
    end

    test "offers the called pipeline after those that matched",
         %{tenant: tenant, admin: admin, helper: helper, caller: caller, exchange: ex} do
      assert PipelineTestFromExchange.owner_choices(ex) == [to_string(caller.id)]
      assert PipelineTestFromExchange.call_choices(ex, admin, tenant.id) == [to_string(helper.id)]
    end

    test "saves the inputs the call was given, and the snapshot passes",
         %{tenant: tenant, admin: admin, helper: helper, exchange: ex} do
      assert {:ok, test} = save(ex, helper, admin, tenant)

      assert test.input["kind"] == "call"
      assert test.input["inputs"] == %{"item_number" => "42"}
      assert test.input["url"] == "http://parts.example/parts/1"
      assert test.name =~ "one of 3 calls"
      assert test.stubs == []

      assert [%{"type" => "call_outcome", "value" => "returned"}, %{"type" => "call_result"}] =
               test.expectations["assertions"]

      assert %{outcome: :passed} = PipelineTests.run(test, tenant.id)
    end

    test "starts from the request and context the call found, when its record holds them",
         %{tenant: tenant, admin: admin, helper: helper, caller: caller} do
      ex = exchange(tenant, caller)

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: helper.id,
        exchange_id: ex.id,
        summary: %{
          "steps" => [%{"id" => "return", "plugin" => "return", "outcome" => "applied"}],
          "called_by" => %{
            "pipeline_id" => caller.id,
            "step_id" => "lookup",
            "path" => "implementation/0",
            "calls" => 1,
            "inputs" => %{"item_number" => "42"},
            "request" => %{
              "method" => "post",
              "url" => "http://parts.example/v2/parts/1",
              "headers" => %{"x-tenant" => "t1"}
            },
            "context" => %{"customer" => "c1"}
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert {:ok, test} = save(ex, helper, admin, tenant)

      assert test.input["method"] == "POST"
      assert test.input["url"] == "http://parts.example/v2/parts/1"
      assert test.input["headers"] == %{"x-tenant" => "t1"}
      assert test.input["context"] == %{"customer" => "c1"}
    end
  end

  describe "refusals" do
    test "an exchange the pipeline neither ran on nor matches", %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})
      other = add_pipeline(tenant, %{host_pattern: "other.example"})
      assert {:error, message} = save(exchange(tenant, pipeline), other, admin, tenant)
      assert message =~ "does not apply to this request"
    end

    # Its steps' calls were never made on the exchange, so none was
    # recorded: the run is refused rather than calling out, and says why.
    test "a pipeline that did not run on the exchange and makes a call",
         %{tenant: tenant, admin: admin} do
      client =
        TestHelpers.create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      token = %{
        "id" => "token",
        "plugin" => "request",
        "settings" => %{
          "url" => "https://auth.example/token",
          "method" => "POST",
          "target" => %{"in" => "vars", "name" => "token"},
          "as_client_id" => client.id
        }
      }

      pipeline = add_pipeline(tenant, %{before: [token]})
      ex = exchange(tenant, pipeline, %{applied_pipeline_ids: []})

      assert {:error, message} = save(ex, pipeline, admin, tenant)
      assert message =~ "step token made a call the recording has no answer for"
      assert message =~ "did not run on this exchange"
    end

    test "a request the saved pipeline no longer applies to", %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})
      ex = exchange(tenant, pipeline, %{url: "http://elsewhere.example/parts/1"})
      assert {:error, message} = save(ex, pipeline, admin, tenant)
      assert message =~ "no longer applies"
    end

    test "a binary request body, whole or cut", %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{})

      for cut? <- [false, true] do
        ex =
          exchange(tenant, pipeline, %{
            method: :post,
            request_headers: %{"content-type" => "application/octet-stream"},
            request_storage_type: :inline_binary,
            request_binary_body: <<0x89, "PNG", 0xCF, 0xFF, 0x00, 0xA7>>,
            request_body_size: if(cut?, do: 90_000, else: 8),
            request_is_truncated: cut?
          })

        assert {:error, message} = save(ex, pipeline, admin, tenant)
        assert message =~ "the request body is binary"
      end
    end
  end

  test "a [REDACTED] value a step reads is flagged; one nothing reads is not",
       %{tenant: tenant, admin: admin} do
    # A choice on the Authorization header: the value the recording redacted
    # decides which branch runs.
    choice = %{
      "type" => "choice",
      "id" => "auth",
      "branches" => [
        %{
          "when" => [
            %{
              "type" => "header",
              "name" => "authorization",
              "operator" => "equals",
              "value" => "[REDACTED]"
            }
          ],
          "steps" => [set_header("mark", "X-Branch", "redacted")]
        }
      ]
    }

    pipeline = add_pipeline(tenant, %{before: [choice]})

    ex =
      exchange(tenant, pipeline, %{
        request_headers: %{"authorization" => "[REDACTED]", "cookie" => "[REDACTED]"}
      })

    assert {:ok, test} = save(ex, pipeline, admin, tenant)
    assert [%{"location" => "header", "name" => "authorization"}] = test.redaction_flags
  end

  test "a log viewer cannot save a test", %{tenant: tenant} do
    viewer = member(tenant, "log_viewer")
    pipeline = add_pipeline(tenant, %{})

    assert {:error, _message} = save(exchange(tenant, pipeline), pipeline, viewer, tenant)
    assert Ash.read!(PipelineTest, tenant: tenant.id, authorize?: false) == []
  end

  test "a pipeline's export carries its tests, and an import recreates them (format 7)",
       %{tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
    {:ok, saved} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    exported = Exporter.export_pipeline(pipeline)
    # Tests arrived in format 7; a later version still carries them.
    assert exported["format_version"] >= 7
    assert [%{"name" => name, "stubs" => [%{"kind" => "upstream"}]}] = exported["tests"]
    assert name == saved.name

    copy = add_pipeline(tenant, %{priority: 200, after: [set_header("tag", "X-Part", "1")]})
    :ok = PipelineTests.import_tests(copy, exported["tests"], admin, tenant.id)

    assert {:ok, [imported]} =
             PipelineTest.list_for_pipeline(copy.id, tenant: tenant.id, authorize?: false)

    assert imported.expectations == saved.expectations
  end

  describe "a test the file does not list" do
    setup %{tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      {:ok, first} = save(exchange(tenant, pipeline), pipeline, admin, tenant)
      {:ok, second} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

      second =
        second
        |> Ash.Changeset.for_update(:update, %{name: "The second"})
        |> Ash.update!(authorize?: false, tenant: tenant.id)

      # The file as it was while the pipeline had both, and with the first only.
      both = Exporter.export_pipeline(pipeline)
      one = Map.update!(both, "tests", &Enum.filter(&1, fn t -> t["name"] == first.name end))
      %{pipeline: pipeline, first: first, second: second, one: one}
    end

    defp test_names(pipeline, tenant) do
      {:ok, tests} =
        PipelineTest.list_for_pipeline(pipeline.id, tenant: tenant.id, authorize?: false)

      tests |> Enum.map(& &1.name) |> Enum.sort()
    end

    test "an export writes an empty list for a pipeline without tests", %{tenant: tenant} do
      bare = add_pipeline(tenant, %{priority: 300})
      assert Exporter.export_pipeline(bare)["tests"] == []
    end

    test "is kept under Update existing", ctx do
      yaml = Exporter.to_yaml(ctx.one)

      assert {:ok, _results} =
               Importer.apply_import(yaml, ctx.tenant.id, :update_existing, actor: ctx.admin)

      assert test_names(ctx.pipeline, ctx.tenant) == Enum.sort([ctx.first.name, ctx.second.name])

      # An empty list changes nothing either.
      yaml = ctx.one |> Map.put("tests", []) |> Exporter.to_yaml()

      assert {:ok, _results} =
               Importer.apply_import(yaml, ctx.tenant.id, :update_existing, actor: ctx.admin)

      assert test_names(ctx.pipeline, ctx.tenant) == Enum.sort([ctx.first.name, ctx.second.name])
    end

    test "is removed under Overwrite all, and the preview says so first", ctx do
      yaml = Exporter.to_yaml(ctx.one)

      {:ok, preview} =
        Importer.validate(yaml, ctx.tenant.id, mode: :overwrite_all, actor: ctx.admin)

      assert [warning] = Enum.filter(preview.warnings, &(&1 =~ "Overwrite all removes its test"))
      assert warning =~ ctx.second.name

      {:ok, preview} =
        Importer.validate(yaml, ctx.tenant.id, mode: :update_existing, actor: ctx.admin)

      refute Enum.any?(preview.warnings, &(&1 =~ "removes its test"))

      # Nor when the import leaves the pipelines out.
      {:ok, preview} =
        Importer.validate(yaml, ctx.tenant.id,
          mode: :overwrite_all,
          actor: ctx.admin,
          include_pipelines: false
        )

      refute Enum.any?(preview.warnings, &(&1 =~ "removes its test"))

      assert {:ok, _results} =
               Importer.apply_import(yaml, ctx.tenant.id, :overwrite_all, actor: ctx.admin)

      assert test_names(ctx.pipeline, ctx.tenant) == [ctx.first.name]

      # An empty list removes the last one; a file without the key none.
      without = ctx.one |> Map.delete("tests") |> Exporter.to_yaml()

      assert {:ok, _results} =
               Importer.apply_import(without, ctx.tenant.id, :overwrite_all, actor: ctx.admin)

      assert test_names(ctx.pipeline, ctx.tenant) == [ctx.first.name]

      empty = ctx.one |> Map.put("tests", []) |> Exporter.to_yaml()

      assert {:ok, _results} =
               Importer.apply_import(empty, ctx.tenant.id, :overwrite_all, actor: ctx.admin)

      assert test_names(ctx.pipeline, ctx.tenant) == []
    end
  end

  test "an export carries the staleness setting, the owner as owner, and an import keeps it",
       %{tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, %{})
    {:ok, saved} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    saved
    |> Ash.Changeset.for_update(:update, %{
      staleness: %{
        "compare" => "full",
        "headers" => %{"upstream" => ["etag"], "#{pipeline.id}/fetch" => ["x-total"]}
      }
    })
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    [exported] = Exporter.export_pipeline(pipeline)["tests"]

    assert exported["staleness"] == %{
             "compare" => "full",
             "headers" => %{"upstream" => ["etag"], "owner/fetch" => ["x-total"]}
           }

    copy = add_pipeline(tenant, %{priority: 200})
    :ok = PipelineTests.import_tests(copy, [exported], admin, tenant.id)

    assert {:ok, [imported]} =
             PipelineTest.list_for_pipeline(copy.id, tenant: tenant.id, authorize?: false)

    # Stored under the new pipeline's id, as its stubs are.
    assert imported.staleness == %{
             "compare" => "full",
             "headers" => %{"upstream" => ["etag"], "#{copy.id}/fetch" => ["x-total"]}
           }

    # A document from before the setting imports with the default.
    older = add_pipeline(tenant, %{priority: 300})
    :ok = PipelineTests.import_tests(older, [Map.delete(exported, "staleness")], admin, tenant.id)

    assert {:ok, [default]} =
             PipelineTest.list_for_pipeline(older.id, tenant: tenant.id, authorize?: false)

    assert default.staleness == %{}
  end

  test "an export masks a test's recorded values for a viewer who sees them masked", %{
    admin: admin
  } do
    tenant = TestHelpers.create_tenant(%{mask_headers: ["x-api-key"]})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    pipeline = add_pipeline(tenant, %{})

    ex =
      exchange(tenant, pipeline, %{request_headers: %{"x-api-key" => "k-123", "accept" => "*/*"}})

    {:ok, _test} = save(ex, pipeline, admin, tenant)

    [masked] = Exporter.export_pipeline(pipeline, nil, nil, scope: tenant.id)["tests"]
    assert masked["masked"] == true
    assert masked["input"]["headers"]["x-api-key"] == "**********"
    assert [%{"request_headers" => %{"x-api-key" => "**********"}}] = masked["stubs"]

    sent =
      Enum.find(masked["expectations"]["assertions"], &(&1["header_name"] == "x-api-key"))

    assert sent["value"] == "**********"

    [plain] = Exporter.export_pipeline(pipeline)["tests"]
    refute Map.has_key?(plain, "masked")
    assert plain["input"]["headers"]["x-api-key"] == "k-123"
  end

  test "an import with a malformed test keeps the pipeline's tests", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    {:ok, kept} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    [good] = Exporter.export_pipeline(pipeline)["tests"]
    bad = [good, %{"name" => "bad", "input" => %{}, "stubs" => [%{"kind" => "nonsense"}]}]

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, ["1 of 2 tests could not be imported, so none were"]} =
               PipelineTests.import_tests(pipeline, bad, admin, tenant.id)
    end)

    assert {:ok, [%{id: id}]} =
             PipelineTest.list_for_pipeline(pipeline.id, tenant: tenant.id, authorize?: false)

    assert id == kept.id
  end

  test "a file whose tests hold something that is no document fails them, not the import", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    {:ok, kept} = save(exchange(tenant, pipeline), pipeline, admin, tenant)
    yaml = pipeline |> Exporter.export_pipeline() |> Map.put("tests", ["x"]) |> Exporter.to_yaml()

    ExUnit.CaptureLog.capture_log(fn ->
      for mode <- [:update_existing, :overwrite_all] do
        assert {:ok, results} = Importer.apply_import(yaml, tenant.id, mode, actor: admin)
        assert results.pipelines.failed == 1, inspect(results.pipelines)
        assert [error] = results.pipelines.errors
        assert error =~ "its tests were not imported"
        assert error =~ "test 1 is not a document"
      end
    end)

    assert {:ok, [%{id: id}]} =
             PipelineTest.list_for_pipeline(pipeline.id, tenant: tenant.id, authorize?: false)

    assert id == kept.id
  end

  test "a test without a name is refused in a merge, which would add a copy each time", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    {:ok, kept} = save(exchange(tenant, pipeline), pipeline, admin, tenant)
    [good] = Exporter.export_pipeline(pipeline)["tests"]
    nameless = Map.delete(good, "name")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, [reason]} =
               PipelineTests.import_tests(pipeline, [nameless], admin, tenant.id, %{},
                 keep_unlisted: true
               )

      assert reason =~ "test 1 has no name"
    end)

    assert {:ok, [%{id: id}]} =
             PipelineTest.list_for_pipeline(pipeline.id, tenant: tenant.id, authorize?: false)

    assert id == kept.id

    # Replacing the list needs no name to match by.
    assert :ok = PipelineTests.import_tests(pipeline, [nameless], admin, tenant.id)

    assert {:ok, [%{name: "Imported test"}]} =
             PipelineTest.list_for_pipeline(pipeline.id, tenant: tenant.id, authorize?: false)
  end

  test "an import with a stub body that is not base64 keeps the pipeline's tests", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    {:ok, kept} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    [good] = Exporter.export_pipeline(pipeline)["tests"]

    bad =
      update_in(good, ["stubs"], fn [stub | rest] ->
        [Map.put(stub, "response_binary_body_base64", "not base64!") | rest]
      end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, [_reason]} =
               PipelineTests.import_tests(pipeline, [good, bad], admin, tenant.id)
    end)

    assert {:ok, [%{id: id}]} =
             PipelineTest.list_for_pipeline(pipeline.id, tenant: tenant.id, authorize?: false)

    assert id == kept.id
  end

  test "a callee's stub is re-pointed where the callee landed in the same import", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    callee = add_pipeline(tenant, %{priority: 300})
    {:ok, _saved} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    [test] = Exporter.export_pipeline(pipeline)["tests"]
    exported_callee = Ecto.UUID.generate()

    call_stub =
      test["stubs"]
      |> hd()
      |> Map.merge(%{
        "kind" => "call",
        "pipeline_id" => exported_callee,
        "step_id" => "token",
        "ordinal" => 0
      })

    test = Map.update!(test, "stubs", &(&1 ++ [call_stub]))

    :ok =
      PipelineTests.import_tests(pipeline, [test], admin, tenant.id, %{
        exported_callee => callee.id
      })

    assert {:ok, [imported]} =
             PipelineTest.list_for_pipeline(pipeline.id,
               tenant: tenant.id,
               authorize?: false,
               load: [:stubs]
             )

    assert [%{pipeline_id: callee_id}] = Enum.filter(imported.stubs, &(&1.kind == :call))
    assert callee_id == callee.id
  end

  test "renamed steps take the tests' stubs and checks along, a swap included", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    other = add_pipeline(tenant, %{priority: 300})
    {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    stub = fn pipeline_id, step_id ->
      PipelineTestStub
      |> Ash.Changeset.for_create(:create, %{
        pipeline_test_id: test.id,
        kind: :call,
        pipeline_id: pipeline_id,
        step_id: step_id,
        ordinal: 0,
        method: "GET",
        url: "http://token.example/",
        status_code: 200
      })
      |> Ash.create!(tenant: tenant.id, authorize?: false)
    end

    a = stub.(pipeline.id, "a")
    b = stub.(pipeline.id, "b")
    c = stub.(pipeline.id, "c")
    others = stub.(other.id, "a")

    called = fn pipeline_id, step_id ->
      %{
        "type" => "step_called",
        "operator" => "exactly",
        "value" => 1,
        "pipeline_id" => to_string(pipeline_id),
        "step_id" => step_id
      }
    end

    test
    |> Ash.Changeset.for_update(
      :update,
      %{
        expectations: %{
          "combinator" => "and",
          "assertions" => [called.(pipeline.id, "a"), called.(other.id, "a")],
          "groups" => [%{"combinator" => "or", "assertions" => [called.(pipeline.id, "b")]}]
        }
      },
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.update!()

    :ok =
      PipelineTests.rename_steps(tenant.id, pipeline.id, %{"a" => "b", "b" => "a", "c" => "d"})

    test =
      Ash.load!(Ash.get!(PipelineTest, test.id, tenant: tenant.id, authorize?: false), :stubs,
        tenant: tenant.id,
        authorize?: false
      )

    steps = Map.new(test.stubs, &{&1.id, &1.step_id})

    assert Map.take(steps, [a.id, b.id, c.id, others.id]) ==
             %{a.id => "b", b.id => "a", c.id => "d", others.id => "a"}

    assert [%{"step_id" => "b"}, %{"step_id" => "a"}] = test.expectations["assertions"]
    assert [%{"assertions" => [%{"step_id" => "a"}]}] = test.expectations["groups"]
  end

  test "a save leaves the tests alone for a step renamed onto a removed step's id", %{
    tenant: tenant,
    admin: admin
  } do
    pipeline = add_pipeline(tenant, %{})
    {:ok, test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    stub = fn step_id ->
      PipelineTestStub
      |> Ash.Changeset.for_create(:create, %{
        pipeline_test_id: test.id,
        kind: :call,
        pipeline_id: pipeline.id,
        step_id: step_id,
        ordinal: 0,
        method: "GET",
        url: "http://token.example/",
        status_code: 200
      })
      |> Ash.create!(tenant: tenant.id, authorize?: false)
    end

    removed = stub.("a")
    renamed = stub.("b")
    moved = stub.("c")

    step = &%{"plugin" => "set", "id" => &1, "settings" => %{}}
    before = %{pipeline | before: [step.("a"), step.("b"), step.("c")]}
    saved = %{pipeline | before: [step.("a"), step.("d")]}

    log = [
      %{"type" => "set_node", "field" => "step_id", "target" => "b", "to" => "a"},
      %{"type" => "set_node", "field" => "step_id", "target" => "c", "to" => "d"}
    ]

    assert :ok = Alternera.Editing.Kinds.Pipeline.saved(before, saved, log)

    steps =
      PipelineTestStub
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> Map.new(&{&1.id, &1.step_id})

    assert Map.take(steps, [removed.id, renamed.id, moved.id]) ==
             %{removed.id => "a", renamed.id => "b", moved.id => "d"}
  end

  test "a test goes with its pipeline", %{tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, %{})
    {:ok, _test} = save(exchange(tenant, pipeline), pipeline, admin, tenant)

    Ash.destroy!(pipeline, authorize?: false, tenant: tenant.id)

    assert Ash.read!(PipelineTest, tenant: tenant.id, authorize?: false) == []
  end
end
