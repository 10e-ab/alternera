defmodule AlterneraProxy.Pipelines.TriggersMessageRunTest do
  @moduledoc """
  A source trigger's run for one message (`Triggers.MessageRun`): the
  message's body reaches the pipeline as the run's request body, the rest
  of it and the trigger's inputs as call inputs, the run is
  recorded under the message's URL in the message's trace, and what the
  verdict reads comes back: the status of a pipeline that failed or
  answered, and a `Retry-After`.

  async: false — runs go through `Proxy.ForwardCall`, whose handler and the
  application's recorder write in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.Trigger
  alias AlterneraProxy.Pipelines.Triggers.MessageRun
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Settings
  alias AlterneraProxy.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    %{tenant: tenant, user: user}
  end

  defp consumer(ctx, implementation, attrs \\ %{}, pipeline_attrs \\ %{}) do
    pipeline =
      insert_pipeline(
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            name: "work #{System.unique_integer([:positive])}",
            host_pattern: "queue.invalid",
            enabled: true,
            private: true,
            before: [],
            implementation: implementation,
            after: [],
            parameters: [
              %{"name" => "message", "type" => "json", "required" => true},
              %{"name" => "region", "required" => false}
            ]
          },
          pipeline_attrs
        )
      )

    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "c#{System.unique_integer([:positive])}",
          pipeline_id: pipeline.id,
          proxy_user_id: ctx.user.id,
          mode: :source,
          source: "memory_queue",
          source_settings: %{"queue" => "orders"},
          inputs: %{"region" => "eu"}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp message(attrs \\ %{}) do
    Map.merge(
      %{
        id: "m 1",
        handle: "h-1",
        body: ~s({"order": 7}),
        attributes: %{},
        receive_count: 2,
        sent_at: ~U[2026-11-14 10:00:00Z]
      },
      attrs
    )
  end

  defp exchange(id, attempts \\ 100) do
    case TrafficRepo.query!(
           "SELECT url, status_code, trace_id FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(id)]
         ).rows do
      [row] ->
        row

      [] when attempts > 0 ->
        Process.sleep(20)
        exchange(id, attempts - 1)
    end
  end

  test "the pipeline gets the message and the trigger's inputs; a Fail's status comes back",
       ctx do
    trigger =
      consumer(ctx, [
        %{
          "id" => "f",
          "plugin" => "fail",
          "settings" => %{
            "status" => 422,
            "message" =>
              "order ${input.message.json.order} in ${input.region}, " <>
                "delivery ${input.message.receive_count}, sent ${input.message.sent_at}"
          }
        }
      ])

    assert %{
             outcome: :failed,
             status: 422,
             message_id: "m 1",
             receive_count: 2,
             retry_after_ms: nil,
             error: error
           } = MessageRun.run(trigger, message())

    assert error =~ "order 7 in eu, delivery 2, sent 2026-11-14T10:00:00Z"
  end

  test "the body is the run's request body, typed by whether it parses as JSON", ctx do
    trigger =
      consumer(ctx, [
        %{
          "id" => "echo",
          "plugin" => "respond",
          "settings" => %{"status" => 422, "body_from" => %{"in" => "request_body"}}
        }
      ])

    assert %{status: 422, error: error} =
             MessageRun.run(trigger, message(%{body: "plain words"}))

    assert error == "422 plain words"

    assert MessageRun.request("s", message(%{body: "7"}), MessageRun.input(message(%{body: "7"}))) ==
             %{
               url: MessageRun.url("s", "m 1"),
               method: "POST",
               headers: [{"content-type", "text/plain; charset=utf-8"}],
               body: "7"
             }

    assert MessageRun.request("s", message(), MessageRun.input(message())).headers ==
             [{"content-type", "application/json"}]

    binary = message(%{body: <<0xFF, 0xFE>>})

    assert MessageRun.request("s", binary, MessageRun.input(binary)).headers ==
             [{"content-type", "application/octet-stream"}]
  end

  test "a body that is not text still runs, as the request's body", ctx do
    trigger =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    assert %{outcome: :done, status: 200, unfit: false} =
             MessageRun.run(trigger, message(%{body: <<0xFF, 0xFE>>}))
  end

  test "attributes that cannot be encoded as JSON fail at once, unfit", ctx do
    trigger =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    assert %{outcome: :failed, exchange_id: nil, unfit: true, error: error} =
             MessageRun.run(trigger, message(%{attributes: %{"k" => <<0xFF, 0xFE>>}}))

    assert error =~ "cannot be passed as the input message"
  end

  describe "the schema of the input message" do
    defp with_schema(schema),
      do: %{
        parameters: [
          %{"name" => "message", "type" => "json", "required" => true, "schema" => schema},
          %{"name" => "region", "required" => false}
        ]
      }

    @envelope %{
      "type" => "object",
      "required" => ["json"],
      "properties" => %{
        "json" => %{"type" => "object", "required" => ["order"]}
      }
    }

    test "a message that does not match it fails at once, unfit, naming the mismatch", ctx do
      trigger =
        consumer(
          ctx,
          [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}],
          %{},
          with_schema(@envelope)
        )

      assert %{outcome: :done, status: 200, unfit: false} = MessageRun.run(trigger, message())

      assert %{outcome: :failed, exchange_id: nil, status: nil, unfit: true, error: error} =
               MessageRun.run(trigger, message(%{body: ~s({"serial": 7})}))

      assert error =~ "does not match the schema of the input message"
      assert error =~ "order"
    end

    test "a schema that cannot be read fails the run, not the message: it is retried", ctx do
      {:ok, schema} =
        Schema.create(%{tenant_id: ctx.tenant.id, name: "orders/Gone", body: @envelope},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      trigger =
        consumer(
          ctx,
          [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}],
          %{},
          with_schema("orders/Gone")
        )

      # Gone from under the pipeline, as a delete that its use would refuse.
      Repo.query!("DELETE FROM pipeline_schemas WHERE id = $1", [Ecto.UUID.dump!(schema.id)])
      Pipelines.Cache.clear(ctx.tenant.id)

      assert %{outcome: :failed, unfit: false, status: 500, error: error} =
               MessageRun.run(trigger, message())

      assert error =~ "orders/Gone"
    end

    test "a message passed without json for its size is not judged by it: it is retried",
         ctx do
      trigger =
        consumer(
          ctx,
          [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}],
          %{},
          Map.put(with_schema(@envelope), :body_max_bytes, 0)
        )

      cap = max(Settings.get_body_inspect_max_bytes(ctx.tenant.id), Location.max_var_bytes())
      body = Jason.encode!(%{"order" => 7, "s" => String.duplicate("x", cap)})

      # Binding still refuses the null json, as a failure of the run.
      assert %{outcome: :failed, unfit: false, status: 500} =
               MessageRun.run(trigger, message(%{body: body}))
    end
  end

  test "the pipeline's On error answers its run: a Validate failure is the step's 400", ctx do
    validate = [
      %{
        "id" => "shape",
        "plugin" => "validate",
        "settings" => %{"schema" => %{"type" => "object", "required" => ["serial"]}}
      }
    ]

    answer_error = [
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{
          "status" => "${error.status}",
          "body" => "${error.type} at ${error.step_id} in ${error.step.id}"
        }
      }
    ]

    trigger = consumer(ctx, validate, %{}, %{on_error: answer_error})

    assert %{outcome: :failed, status: 400, unfit: false, error: error} =
             MessageRun.run(trigger, message())

    # `step_id` names the failed step, as on traffic, not the call-harness
    # step the run's failure passed through.
    assert error =~ "validation at shape in shape"

    # Without an On error the run gets the status the step declares for it.
    bare = consumer(ctx, validate)
    assert %{outcome: :failed, status: 400} = MessageRun.run(bare, message())
  end

  test "a 2xx answer is done, recorded under the message's URL", ctx do
    trigger =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    assert %{outcome: :done, status: 200, exchange_id: id} = MessageRun.run(trigger, message())
    assert [url, 200, _trace] = exchange(id)
    assert url =~ "/#{trigger.name}/m%201"
  end

  test "an answer's Retry-After comes back, and a traceparent puts the run in its trace", ctx do
    trigger =
      consumer(ctx, [
        %{
          "id" => "r",
          "plugin" => "respond",
          "settings" => %{
            "status" => 503,
            "headers" => [%{"name" => "Retry-After", "value" => "7"}],
            "body" => "busy"
          }
        }
      ])

    traceparent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

    assert %{outcome: :failed, status: 503, retry_after_ms: 7_000, exchange_id: id} =
             MessageRun.run(trigger, message(%{attributes: %{"traceparent" => traceparent}}))

    assert [_url, 503, trace_id] = exchange(id)
    assert Ecto.UUID.cast!(trace_id) == "0af76519-16cd-43dd-8448-eb211c80319c"
  end

  test "a body larger than an input may be still runs: the cap is the pipeline's", ctx do
    cap = max(Settings.get_body_inspect_max_bytes(ctx.tenant.id), Location.max_var_bytes())
    body = Jason.encode!(%{"s" => String.duplicate("x", cap), "n" => 7})

    reads_body = [
      %{
        "id" => "read",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "request_body", "path" => "n"},
          "target" => %{"in" => "vars", "name" => "n"}
        }
      },
      %{
        "id" => "echo",
        "plugin" => "respond",
        "settings" => %{"status" => 422, "body_from" => %{"in" => "vars", "name" => "n"}}
      }
    ]

    # Over the tenant's cap, a body step refuses it: 413, which rejects it.
    trigger = consumer(ctx, reads_body)

    assert %{outcome: :failed, status: 413, unfit: false} =
             MessageRun.run(trigger, message(%{body: body}))

    # A pipeline whose body limit takes it reads it whole.
    trigger = consumer(ctx, reads_body, %{}, %{body_max_bytes: cap * 2})
    assert %{status: 422, error: "422 7"} = MessageRun.run(trigger, message(%{body: body}))

    # A pipeline that never reads the body is not held to it.
    trigger =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    assert %{outcome: :done, status: 200, unfit: false} =
             MessageRun.run(trigger, message(%{body: body}))
  end

  test "a JSON message whose json is larger than an input may runs without json", ctx do
    trigger =
      consumer(
        ctx,
        [
          %{
            "id" => "f",
            "plugin" => "fail",
            "settings" => %{"status" => 422, "message" => "json ${input.message.json}."}
          }
        ],
        %{},
        %{body_max_bytes: 0}
      )

    cap = max(Settings.get_body_inspect_max_bytes(ctx.tenant.id), Location.max_var_bytes())
    body = Jason.encode!(%{"s" => String.duplicate("x", cap)})

    assert %{status: 422, unfit: false, error: error} =
             MessageRun.run(trigger, message(%{body: body}))

    refute error =~ "xxxx"
  end

  test "the input holds the message without its handle; json only for an object or array" do
    input = MessageRun.input(message(%{attributes: %{"k" => "v"}}))

    assert input == %{
             "id" => "m 1",
             "json" => %{"order" => 7},
             "attributes" => %{"k" => "v"},
             "receive_count" => 2,
             "sent_at" => "2026-11-14T10:00:00Z"
           }

    assert MessageRun.input(message(%{body: "7", sent_at: nil}))["json"] == nil
    assert MessageRun.input(message(%{body: "7", sent_at: nil}))["sent_at"] == nil
  end

  defp read_order(attrs \\ %{}) do
    Map.merge(
      %{
        "id" => "s",
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{
              "to" => %{"in" => "vars", "name" => "order"},
              "from" => %{"in" => "request_body", "path" => "order"}
            }
          ]
        }
      },
      attrs
    )
  end

  defp over_cap_body(ctx) do
    cap = Settings.get_body_inspect_max_bytes(ctx.tenant.id)
    Jason.encode!(%{"order" => 1, "pad" => String.duplicate("x", cap)})
  end

  describe "a run never bypasses a body it cannot take" do
    test "a pipeline that says bypass fails the step that reads the body, 413", ctx do
      trigger = consumer(ctx, [read_order()], %{}, %{over_limit: "bypass"})

      assert %{outcome: :failed, status: 413, unfit: false, error: error} =
               MessageRun.run(trigger, message(%{body: over_cap_body(ctx)}))

      assert error =~ "body_too_large"
    end

    test "a called pipeline that says bypass fails its step, so the call fails", ctx do
      callee =
        insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "mask #{System.unique_integer([:positive])}",
          host_pattern: "queue.invalid",
          enabled: true,
          private: true,
          over_limit: "bypass",
          before: [],
          implementation: [read_order()],
          after: []
        })

      trigger =
        consumer(
          ctx,
          [%{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}],
          %{},
          %{over_limit: "bypass"}
        )

      assert %{outcome: :failed, status: status, error: error} =
               MessageRun.run(trigger, message(%{body: over_cap_body(ctx)}))

      assert status == 413
      assert error =~ "body_too_large"
    end

    test "a catch that goes on or answers 200 does not carry the run past the refusal",
         ctx do
      for {name, catch_steps} <- [
            {"continue", []},
            {"respond",
             [%{"id" => "ok", "plugin" => "respond", "settings" => %{"status" => 200}}]}
          ] do
        trigger =
          consumer(
            ctx,
            [
              %{
                "type" => "try",
                "id" => "t",
                "steps" => [read_order()],
                "catches" => [
                  %{"errors" => ["body_too_large"], "steps" => catch_steps, "then" => "continue"}
                ]
              },
              %{"id" => "r", "plugin" => "respond", "settings" => %{"status" => 200}}
            ],
            %{},
            %{over_limit: "bypass"}
          )

        assert %{outcome: :failed, status: 413, error: error} =
                 MessageRun.run(trigger, message(%{body: over_cap_body(ctx)})),
               name

        assert error =~ "body_too_large"
      end
    end

    test "a catch that answers with an error status answers with it", ctx do
      trigger =
        consumer(
          ctx,
          [
            %{
              "type" => "try",
              "id" => "t",
              "steps" => [read_order()],
              "catches" => [
                %{
                  "errors" => ["body_too_large"],
                  "steps" => [
                    %{"id" => "no", "plugin" => "respond", "settings" => %{"status" => 422}}
                  ],
                  "then" => "continue"
                }
              ]
            }
          ],
          %{},
          %{over_limit: "bypass"}
        )

      assert %{outcome: :failed, status: 422} =
               MessageRun.run(trigger, message(%{body: over_cap_body(ctx)}))
    end

    test "the pipeline's On error answering 200 does not carry the run past the refusal",
         ctx do
      trigger =
        consumer(ctx, [read_order()], %{}, %{
          over_limit: "bypass",
          on_error: [%{"id" => "ok", "plugin" => "respond", "settings" => %{"status" => 200}}]
        })

      assert %{outcome: :failed, status: 413} =
               MessageRun.run(trigger, message(%{body: over_cap_body(ctx)}))
    end

    test "a body the tenant does not transform fails the step that reads it", ctx do
      tenant = create_tenant(%{body_transformations_enabled: false})
      user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
      ctx = %{ctx | tenant: tenant, user: user}
      trigger = consumer(ctx, [read_order()], %{}, %{over_limit: "bypass"})

      assert %{outcome: :failed, status: status, error: error} =
               MessageRun.run(trigger, message())

      assert status >= 500
      assert error =~ "body_unavailable"
    end

    test "a step's continue policy does not carry the run past the refusal", ctx do
      trigger =
        consumer(
          ctx,
          [
            read_order(%{"on_error" => "continue"}),
            %{"id" => "r", "plugin" => "respond", "settings" => %{"status" => 200}}
          ],
          %{},
          %{over_limit: "bypass"}
        )

      assert %{outcome: :failed, status: 413, error: error} =
               MessageRun.run(trigger, message(%{body: over_cap_body(ctx)}))

      assert error =~ "body_too_large"
    end
  end
end
