defmodule Alternera.Pipelines.TriggersAnypointConsumeTest do
  @moduledoc """
  A source trigger over Anypoint MQ (`AnypointMq.Source`) with the proxy
  around it: the runner polls the source, the source's calls carry the
  token of the tenant's auth profile for the broker's host, the pipeline
  runs once per message, and each message is settled by how its run ended
  (an ack, or a lock whose time to live is the retry's delay).

  No broker: the forward call module is swapped for one that plays the
  broker for its host and hands every other call (a message's run) to the
  real `Proxy.ForwardCall`; the auth profile's token endpoint is the
  internal HTTP client's stub.

  async: false — the forward call module and the token endpoint are
  stubbed through the application env, the token cache is a named
  process, and the runner writes the trigger's state outside the
  sandbox's ownership.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Test.StubInternalHttpClient, as: Stub
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.AuthTokenCache

  @moduletag timeout: 60_000

  @host "mq.example.test"
  @broker "https://#{@host}/api/v1"

  defmodule Broker do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    # Plays the broker for its host: hands out the messages it holds once
    # each, then 204; answers every settle successful per entry; tells the
    # test of every call. Any other call goes to the real forward call.
    @impl true
    def request(call, opts) do
      if URI.parse(call.url).host == "mq.example.test" do
        %{test: test} = Agent.get(__MODULE__, & &1)
        {"authorization", authorization} = List.keyfind(call.headers, "authorization", 0)
        send(test, {:broker, call.method, call.url, authorization, decoded(call.body)})
        answer(call)
      else
        ForwardCall.request(call, opts)
      end
    end

    defp answer(%{method: "GET"}) do
      case Agent.get_and_update(__MODULE__, &{&1.pending, %{&1 | pending: []}}) do
        [] -> reply(204, "")
        messages -> reply(200, Jason.encode!(messages))
      end
    end

    defp answer(call) do
      rows =
        for row <- decoded(call.body),
            do: %{
              "messageId" => row["messageId"],
              "lockId" => row["lockId"],
              "status" => "successful"
            }

      reply(200, Jason.encode!(rows))
    end

    defp decoded(""), do: nil
    defp decoded(body), do: Jason.decode!(body)

    defp reply(status, body),
      do:
        {:ok,
         %{
           status: status,
           headers: [{"content-type", "application/json"}],
           body: body,
           exchange_id: "broker-#{System.unique_integer([:positive])}"
         }}
  end

  setup do
    checkout_proxy_repos!()

    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, Broker)
    # A runner writes its counts every 2 000 ms: more often here, so a test
    # waits on the settles it needs, not on a write.
    previous_flush = Application.get_env(:alternera, :trigger_state_flush_every_ms)
    Application.put_env(:alternera, :trigger_state_flush_every_ms, 100)

    on_exit(fn ->
      if previous_flush,
        do: Application.put_env(:alternera, :trigger_state_flush_every_ms, previous_flush),
        else: Application.delete_env(:alternera, :trigger_state_flush_every_ms)

      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
    end)

    Stub.install()
    Stub.stub(fn _request -> Stub.json(%{"access_token" => "mq-token", "expires_in" => 3600}) end)

    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Anypoint MQ",
          host_pattern: @host,
          grant_type: :oauth2_client_credentials,
          token_url: "#{@broker}/authorize",
          client_id: "app",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    AuthHostMatcher.invalidate(tenant.id)

    on_exit(fn ->
      AuthTokenCache.invalidate_profile(profile.id)
      AuthHostMatcher.invalidate(tenant.id)
    end)

    %{tenant: tenant, user: user}
  end

  defp broker(messages) do
    test = self()

    start_supervised!(%{
      id: Broker,
      start: {Agent, :start_link, [fn -> %{test: test, pending: messages} end, [name: Broker]]}
    })
  end

  defp message(id) do
    %{
      "headers" => %{
        "messageId" => id,
        "lockId" => "lock-" <> id,
        "deliveryCount" => "1",
        "created" => "Sun, 15 Nov 2026 09:00:00 GMT"
      },
      "properties" => %{"source" => "erp"},
      "body" => ~s({"order": "#{id}"})
    }
  end

  defp consumer(ctx, steps) do
    pipeline =
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "work #{System.unique_integer([:positive])}",
        host_pattern: "queue.invalid",
        enabled: true,
        private: true,
        before: [],
        implementation: steps,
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
        source: "anypoint_mq",
        source_settings: %{
          "broker_url" => @broker,
          "organization_id" => "org-1",
          "environment_id" => "env-1",
          "destination" => "orders"
        },
        record_runs: false,
        max_parallel: 2,
        retry_base_ms: 5_000,
        retry_max_ms: 60_000
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp run(trigger, until) do
    {:ok, pid} = Runner.start_link({trigger, 2})
    wait_until(fn -> until.(state(trigger.id)) end)
    ref = Process.monitor(pid)
    Runner.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000
    state(trigger.id)
  end

  @messages "#{@broker}/organizations/org-1/environments/env-1/destinations/orders/messages"

  test "each message runs the pipeline once and is acked, the calls carrying the profile's token",
       ctx do
    broker([message("m1"), message("m2")])
    ok = %{"id" => "return", "plugin" => "return", "settings" => %{"value" => "ok"}}
    trigger = consumer(ctx, [ok])

    state = run(trigger, &(&1.acked == 2))
    assert {state.received, state.acked, state.retried, state.failed} == {2, 2, 0, 0}
    assert state.last_consumer_error == nil

    assert_received {:broker, "GET", @messages <> "?" <> _query, "Bearer mq-token", nil}

    acked =
      for {:broker, "DELETE", @messages, "Bearer mq-token", rows} <- drain(),
          row <- rows,
          do: {row["messageId"], row["lockId"]}

    assert Enum.sort(acked) == [{"m1", "lock-m1"}, {"m2", "lock-m2"}]
  end

  test "a failed run and a rejected one each set the lock's time to live to the delay", ctx do
    broker([message("m1")])

    fail = %{
      "id" => "fail",
      "plugin" => "fail",
      "settings" => %{"type" => "down", "message" => "the ERP is down", "status" => 503}
    }

    trigger = consumer(ctx, [fail])
    state = run(trigger, &(&1.retried == 1))
    assert {state.received, state.acked, state.retried} == {1, 0, 1}

    assert [[%{"messageId" => "m1", "lockId" => "lock-m1", "ttl" => ttl}]] =
             for({:broker, "PATCH", @messages <> "/locks", _auth, rows} <- drain(), do: rows)

    # The first retry waits the trigger's retry base, 5 s, in seconds.
    assert ttl == 5

    broker_restart([message("m2")])

    reject = %{
      "id" => "fail",
      "plugin" => "fail",
      "settings" => %{"type" => "bad", "message" => "bad order", "status" => 422}
    }

    trigger = consumer(ctx, [reject])
    state = run(trigger, &(&1.rejected == 1))
    assert state.rejected == 1

    # The runner settles a reject as a retry (`Verdict.settle_as/4`): the
    # broker's dead-letter queue moves the message on after its limit.
    assert [[%{"messageId" => "m2", "lockId" => "lock-m2", "ttl" => ttl}]] =
             for({:broker, "PATCH", @messages <> "/locks", _auth, rows} <- drain(), do: rows)

    assert ttl >= 1
  end

  defp broker_restart(messages) do
    stop_supervised!(Broker)
    broker(messages)
  end

  defp drain(acc \\ []) do
    receive do
      {:broker, _method, _url, _auth, _rows} = call -> drain([call | acc])
    after
      0 -> Enum.reverse(acc)
    end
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
      {:error, _not_yet} -> %{acked: 0, retried: 0, rejected: 0}
    end
  end

  defp wait_until(check, attempts \\ 750) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the consumer never got there")
      true -> Process.sleep(20) && wait_until(check, attempts - 1)
    end
  end
end
