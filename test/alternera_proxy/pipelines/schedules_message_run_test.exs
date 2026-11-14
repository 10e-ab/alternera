defmodule AlterneraProxy.Pipelines.SchedulesMessageRunTest do
  @moduledoc """
  A consume schedule's run for one message (`Schedules.MessageRun`): the
  message and the schedule's inputs reach the pipeline, the run is
  recorded under the message's URL in the message's trace, and what the
  verdict reads comes back: the status of a pipeline that failed or
  answered, and a `Retry-After`.

  async: false — runs go through `Proxy.ForwardCall`, whose handler and the
  application's recorder write in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.MessageRun
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Settings
  alias AlterneraProxy.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    %{tenant: tenant, user: user}
  end

  defp consumer(ctx, implementation, attrs \\ %{}) do
    pipeline =
      insert_pipeline(%{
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
      })

    Schedule
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "c#{System.unique_integer([:positive])}",
          pipeline_id: pipeline.id,
          proxy_user_id: ctx.user.id,
          mode: :consume,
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

  test "the pipeline gets the message and the schedule's inputs; a Fail's status comes back",
       ctx do
    schedule =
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
           } = MessageRun.run(schedule, message())

    assert error =~ "order 7 in eu, delivery 2, sent 2026-11-14T10:00:00Z"
  end

  test "a body that cannot be encoded as JSON fails at once, unfit", ctx do
    schedule =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    assert %{outcome: :failed, exchange_id: nil, unfit: true, error: error} =
             MessageRun.run(schedule, message(%{body: <<0xFF, 0xFE>>}))

    assert error =~ "cannot be passed as the input message"
  end

  test "a 2xx answer is done, recorded under the message's URL", ctx do
    schedule =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    assert %{outcome: :done, status: 200, exchange_id: id} = MessageRun.run(schedule, message())
    assert [url, 200, _trace] = exchange(id)
    assert url =~ "/#{schedule.name}/m%201"
  end

  test "an answer's Retry-After comes back, and a traceparent puts the run in its trace", ctx do
    schedule =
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
             MessageRun.run(schedule, message(%{attributes: %{"traceparent" => traceparent}}))

    assert [_url, 503, trace_id] = exchange(id)
    assert Ecto.UUID.cast!(trace_id) == "0af76519-16cd-43dd-8448-eb211c80319c"
  end

  test "a message larger than an input may be fails at once, naming the cap", ctx do
    schedule =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    cap = max(Settings.get_body_inspect_max_bytes(ctx.tenant.id), Location.max_var_bytes())

    assert %{outcome: :failed, status: nil, exchange_id: nil, error: error, unfit: true} =
             MessageRun.run(schedule, message(%{body: String.duplicate("x", cap + 1)}))

    assert error =~ "over the #{cap} a variable may hold"
    assert error =~ "body_inspect_max_bytes"
  end

  test "a JSON message that fits only without its json copy runs without json", ctx do
    schedule =
      consumer(ctx, [%{"id" => "r", "plugin" => "return", "settings" => %{"value" => ""}}])

    cap = max(Settings.get_body_inspect_max_bytes(ctx.tenant.id), Location.max_var_bytes())
    # The body alone fits; the body and its parsed copy do not.
    body = Jason.encode!(%{"s" => String.duplicate("x", div(cap * 6, 10))})

    assert %{outcome: :done, status: 200, unfit: false} =
             MessageRun.run(schedule, message(%{body: body}))
  end

  test "the input holds the message without its handle; json only for an object or array" do
    input = MessageRun.input(message(%{attributes: %{"k" => "v"}}))

    assert input == %{
             "id" => "m 1",
             "body" => ~s({"order": 7}),
             "json" => %{"order" => 7},
             "attributes" => %{"k" => "v"},
             "receive_count" => 2,
             "sent_at" => "2026-11-14T10:00:00Z"
           }

    assert MessageRun.input(message(%{body: "7", sent_at: nil}))["json"] == nil
    assert MessageRun.input(message(%{body: "7", sent_at: nil}))["sent_at"] == nil
  end
end
