defmodule Alternera.Pipelines.TriggersSqsConsumeTest do
  @moduledoc """
  A source trigger over a real queue: the SQS source (`Sqs.Source`)
  against ElasticMQ, its calls through the proxy's own forward call as the
  trigger's proxy user, its secret revealed from the tenant's secrets, and
  a pipeline run for each message, which acks it; and the source's calls
  counted towards the proxy user's usage plan, as the runs are.

  ElasticMQ speaks SQS's JSON protocol and does not check signatures. Left
  out by default; with ElasticMQ on port 9324 (`ELASTICMQ_URL` for another
  place, a loopback one: the test config's SSRF allowlist takes only that):

      docker run -d --name alternera-elasticmq -p 9324:9324 softwaremill/elasticmq-native
      MIX_TEST_PARTITION=… mix test --only elasticmq

  async: false — the runner writes the trigger's state outside the
  sandbox's ownership, as `TriggersConsumeTest` does.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers

  alias Alternera.Accounts.UsagePlan
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Proxy.CallerLimits
  alias Alternera.Proxy.CallerLimits.Plans

  @moduletag :elasticmq
  @moduletag timeout: 60_000

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    :ok
  end

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    create_variable(tenant.id, "SQS_SECRET", "not-checked", secret: true)

    base = System.get_env("ELASTICMQ_URL", "http://127.0.0.1:9324")
    name = "alternera-consume-#{System.unique_integer([:positive])}"
    {200, %{"QueueUrl" => named}} = sqs(base, "CreateQueue", %{"QueueName" => name})
    # ElasticMQ names a queue under its own address (`localhost:9324`),
    # whatever port it is published on.
    queue_url = base <> URI.parse(named).path
    on_exit(fn -> sqs(base, "DeleteQueue", %{"QueueUrl" => queue_url}) end)

    %{tenant: tenant, user: user, base: base, queue_url: queue_url}
  end

  test "each message runs the pipeline once and is deleted from the queue", ctx do
    for n <- 1..3 do
      {200, _sent} =
        sqs(ctx.base, "SendMessage", %{
          "QueueUrl" => ctx.queue_url,
          "MessageBody" => ~s({"n": #{n}})
        })
    end

    trigger = consumer!(ctx)

    {:ok, pid} = Runner.start_link({trigger, 2})

    wait_until(fn -> state(trigger.id).acked == 3 end)
    ref = Process.monitor(pid)
    Runner.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000

    state = state(trigger.id)
    assert {state.received, state.acked, state.retried, state.failed} == {3, 3, 0, 0}
    assert state.last_consumer_error == nil

    {200, %{"Attributes" => attributes}} =
      sqs(ctx.base, "GetQueueAttributes", %{
        "QueueUrl" => ctx.queue_url,
        "AttributeNames" => [
          "ApproximateNumberOfMessages",
          "ApproximateNumberOfMessagesNotVisible"
        ]
      })

    assert attributes["ApproximateNumberOfMessages"] == "0"
    assert attributes["ApproximateNumberOfMessagesNotVisible"] == "0"
  end

  @tag timeout: 150_000
  test "ten large messages whose answer is past 16 MiB come back in smaller polls", ctx do
    # Each body is quotes, which the answer's JSON escapes to twice their
    # size: ten make an answer of about 20 MB, over the 16 MiB an outbound
    # call reads (`Outbound.max_response_bytes/0`). That poll fails
    # `response_too_large`, its messages stay hidden for their hold
    # (timeout_ms 1 000 times the 5 runs a message may wait, and 30 000 ms
    # to settle), and the runner asks for five at a time from then on.
    body = String.duplicate(~s("), 1_000_000)

    for _n <- 1..10 do
      {200, _sent} =
        sqs(ctx.base, "SendMessage", %{"QueueUrl" => ctx.queue_url, "MessageBody" => body})
    end

    trigger = consumer!(ctx, batch_size: 10, timeout_ms: 1_000)
    {:ok, pid} = Runner.start_link({trigger, 2})

    wait_until(fn -> :sys.get_state(pid).poll_limit == 5 end)
    wait_until(fn -> state(trigger.id).acked == 10 end, 5_000)
    ref = Process.monitor(pid)
    Runner.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000

    state = state(trigger.id)
    assert {state.received, state.acked} == {10, 10}
    assert state.last_consumer_error =~ "could not receive: response_too_large"
  end

  test "the source's calls count towards the proxy user's usage plan, as the runs do", ctx do
    plan =
      UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: ctx.tenant.id, name: "consumer", quota_requests: 1_000, quota_period: :day},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    ctx.user
    |> Ash.Changeset.for_update(:update, %{usage_plan_id: plan.id}, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)

    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    on_exit(fn ->
      :ets.match_delete(Plans.table(), {{ctx.tenant.id, :_}, :_})
      :ets.match_delete(Plans.table(), {{ctx.tenant.id, :_, :_}, :_})
      CallerLimits.forget(ctx.tenant.id, "user:" <> ctx.user.id)
    end)

    {200, _sent} =
      sqs(ctx.base, "SendMessage", %{"QueueUrl" => ctx.queue_url, "MessageBody" => "1"})

    trigger = consumer!(ctx)
    {:ok, pid} = Runner.start_link({trigger, 2})
    wait_until(fn -> state(trigger.id).acked == 1 end)
    ref = Process.monitor(pid)
    Runner.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000

    # A receive, the run, a delete, and the poll that was waiting at the stop.
    {:ok, usage} = CallerLimits.usage(ctx.tenant.id, "user:" <> ctx.user.id)
    assert [%{bucket: "forward", used: used}] = Enum.filter(usage, &(&1.period == :day))
    assert used >= 3
  end

  defp consumer!(ctx, attrs \\ []) do
    pipeline =
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "work #{System.unique_integer([:positive])}",
        host_pattern: "queue.invalid",
        enabled: true,
        private: true,
        before: [],
        implementation: [
          %{"id" => "return", "plugin" => "return", "settings" => %{"value" => "ok"}}
        ],
        after: []
      })

    Trigger
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "c#{System.unique_integer([:positive])}",
        pipeline_id: pipeline.id,
        proxy_user_id: ctx.user.id,
        mode: :source,
        source: "sqs",
        source_settings: %{
          "queue_url" => ctx.queue_url,
          "region" => "elasticmq",
          "access_key_id" => "x",
          "secret_access_key" => "{{secret.SQS_SECRET}}"
        },
        record_runs: false,
        max_parallel: 2,
        batch_size: Keyword.get(attrs, :batch_size),
        timeout_ms: Keyword.get(attrs, :timeout_ms, 60_000)
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp state(trigger_id) do
    case Ash.get(
           TriggerState,
           %{
             trigger_id: trigger_id,
             environment_id: Unit.live_uuid()
           },
           authorize?: false
         ) do
      {:ok, state} -> state
      {:error, _not_yet} -> %{acked: 0}
    end
  end

  defp wait_until(check, attempts \\ 750) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the consumer never got there")
      true -> Process.sleep(20) && wait_until(check, attempts - 1)
    end
  end

  # A call to ElasticMQ from the test itself, unsigned.
  defp sqs(base, action, body) do
    request =
      {String.to_charlist(base <> "/"),
       [{~c"x-amz-target", ~c"AmazonSQS." ++ String.to_charlist(action)}],
       ~c"application/x-amz-json-1.0", Jason.encode!(body)}

    {:ok, {{_version, status, _reason}, _headers, answer}} =
      :httpc.request(:post, request, [timeout: 30_000], body_format: :binary)

    {status, if(answer == "", do: nil, else: Jason.decode!(answer))}
  end
end
