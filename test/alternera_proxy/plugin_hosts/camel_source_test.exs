defmodule AlterneraProxy.PluginHosts.CamelSourceTest do
  @moduledoc """
  A Camel route as a source trigger's source (`Plugins.Camel.Source`)
  against a real RabbitMQ: a pool of the Camel package's plugin_host (built
  with `mvn package`) whose route consumes a queue and ends at
  `alternera:source:orders`, called through the SDK's source contract and
  the forward side as a trigger's runner calls it.

  Left out by default; with RabbitMQ on 127.0.0.1:5672 and its management
  API on 15672 (`RABBITMQ_HOST`, `RABBITMQ_USER`, `RABBITMQ_PASSWORD` for
  others than the ones below):

      docker run -d --rm --name alternera-rabbitmq -p 5672:5672 -p 15672:15672 \\
        -e RABBITMQ_DEFAULT_USER=alternera -e RABBITMQ_DEFAULT_PASS=alternera \\
        rabbitmq:4.1-management-alpine
      mix test --only rabbitmq test/alternera_proxy/plugin_hosts/camel_source_test.exs

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.Pipelines.Trigger
  alias AlterneraProxy.Pipelines.Triggers.Runner
  alias AlterneraProxy.Pipelines.Triggers.Source, as: Triggers
  alias AlterneraProxy.Pipelines.TriggerState
  alias AlterneraProxy.Plugin.Provisional.Source, as: Contract
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Host
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec
  alias AlterneraProxy.Plugins.Camel.Source
  alias AlterneraProxy.TrafficRepo

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  if reason = CamelHostRun.skip_reason(@root), do: @moduletag(skip: reason)

  @moduletag :rabbitmq
  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @capabilities Source.capabilities(nil)

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    :ok
  end

  setup %{tmp_dir: tmp_dir} = ctx do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    queue = "alternera-test-#{System.unique_integer([:positive])}"
    declare(queue)
    on_exit(fn -> delete(queue) end)

    File.mkdir_p!(Path.join(tmp_dir, "inbox"))
    File.mkdir_p!(Path.join([tmp_dir, "inbox", "burst"]))
    File.mkdir_p!(Path.join([tmp_dir, "inbox", "picky"]))
    File.write!(Path.join(tmp_dir, "source.yaml"), routes(queue, Path.join(tmp_dir, "inbox")))
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: "camel-source",
      pool: %{min: 1, max: 1},
      root: @root,
      routes: ["file:" <> tmp_dir <> "/*.yaml"],
      protocol: ctx[:protocol] || :http1,
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: tenant.slug,
      env: sweep_env(ctx[:sweep_ms])
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), tenant.id))

    # `@tag protocol: :msgpack`: a host that serves no HTTP, frames alone.
    assert wait_until(fn ->
             case {ctx[:protocol], CamelHostRun.status(Camel, "camel-source")} do
               {:msgpack, {:ok, [%{status: :ready}]}} -> true
               {_http, {:ok, [%{http_port: port}]}} -> is_integer(port)
               _not_yet -> false
             end
           end),
           "the host never served HTTP: #{inspect(CamelHostRun.status(Camel, "camel-source"))}"

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    %{
      tenant: tenant,
      queue: queue,
      inbox: Path.join(tmp_dir, "inbox"),
      log: Path.join(tmp_dir, "host.log")
    }
  end

  # `@tag sweep_ms: n`: the host sweeps its sources every n ms, not 500.
  defp sweep_env(nil), do: []
  defp sweep_env(ms), do: [{"ALTERNERA_SOURCES_SWEEP_MS", to_string(ms)}]

  defp routes(queue, inbox) do
    """
    - beans:
        - name: rabbit
          type: org.springframework.amqp.rabbit.connection.CachingConnectionFactory
          properties:
            host: "#{rabbit_host()}"
            port: 5672
            username: "#{user()}"
            password: "#{password()}"
    - route:
        id: orders.in
        autoStartup: false
        from:
          uri: "spring-rabbitmq:default?queues=#{queue}&autoDeclare=false&acknowledgeMode=MANUAL&asyncConsumer=true&prefetchCount={{alternera:source:prefetch}}&connectionFactory=#rabbit"
          steps:
            - to: "alternera:source:orders"
    - route:
        id: auto.in
        autoStartup: false
        from:
          uri: "spring-rabbitmq:default?queues=#{queue}&autoDeclare=false&asyncConsumer=true&prefetchCount=5&connectionFactory=#rabbit"
          steps:
            - to: "alternera:source:auto"
    - route:
        id: brief.in
        autoStartup: false
        from:
          uri: "spring-rabbitmq:default?queues=#{queue}&autoDeclare=false&acknowledgeMode=MANUAL&asyncConsumer=true&prefetchCount={{alternera:source:prefetch}}&connectionFactory=#rabbit"
          steps:
            - to: "alternera:source:brief?maxParkedMs=1000"
    - route:
        id: files.in
        autoStartup: false
        from:
          uri: "file:#{inbox}?move=.done&initialDelay=0&delay=100"
          steps:
            - to: "alternera:source:files"
    - routeConfiguration:
        id: rejects-aside
        onException:
          - onException:
              exception:
                - alterneraproxy.pluginhost.SourceVerdictException
              onWhen:
                simple: "${exchangeProperty.AlterneraSourceVerdict} == 'reject'"
              handled:
                constant: true
              steps:
                - to: "file:#{inbox}/rejected"
    - route:
        id: picky.in
        routeConfigurationId: rejects-aside
        autoStartup: false
        from:
          uri: "file:#{inbox}/picky?move=.done&initialDelay=0&delay=100"
          steps:
            - to: "alternera:source:picky"
    - route:
        id: burst.in
        autoStartup: false
        from:
          uri: "file:#{inbox}/burst?move=.done&initialDelay=0&delay=50"
          steps:
            - threads:
                poolSize: 4
                maxPoolSize: 4
            - to: "alternera:source:burst?maxParked=2&maxParkedMs=1000"
    """
  end

  # A source opened as a trigger with `max_parallel` 2 and `batch_size` 1
  # opens one: it may hold 3 messages at once.
  defp open(ctx, source \\ "orders", spec \\ %{}) do
    {:ok, opts} =
      Contract.init(Source, %{
        "host" => "camel-source",
        "source" => source,
        "delivery" => Map.get(ctx, :delivery, "pull")
      })

    spec =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          tenant_id: ctx.tenant.id,
          proxy_user_id: nil,
          source: "camel",
          source_settings: %{},
          max_parallel: 2,
          batch_size: 1,
          record_source_calls: :off
        },
        spec
      )

    Contract.open(Source, opts, Triggers.context(spec, Camel, [], @capabilities))
  end

  # What receives bring until `max` came or one waited `wait_ms` for
  # nothing: a receive answers once the first delivery is in.
  defp receive_all(session, max, wait_ms \\ 3_000, hold_ms \\ 30_000, acc \\ []) do
    {:ok, messages} = Contract.receive(Source, session, max - length(acc), wait_ms, hold_ms)
    acc = acc ++ messages

    if messages == [] or length(acc) >= max,
      do: acc,
      else: receive_all(session, max, min(wait_ms, 1_000), hold_ms, acc)
  end

  # What does not depend on how the messages reach the proxy, both ways.
  for delivery <- ~w(pull push) do
    describe "#{delivery} delivery" do
      setup do: %{delivery: unquote(delivery)}

      test "a receive brings the route's deliveries: as many as the trigger holds at once", ctx do
        publish(ctx.queue, 1..10)
        assert {:ok, session} = open(ctx)

        messages = receive_all(session, 10)
        assert length(messages) == 3

        [first | _] = messages
        assert first.id == "m1"
        assert first.body == "msg 1"
        assert first.receive_count == 1
        assert first.attributes["rabbitmq.routing_key"] == ctx.queue
        assert first.attributes["rabbitmq.redelivered"] == "false"
        assert %DateTime{} = first.sent_at
        assert first.attributes["origin"] == "test"

        # Nothing more parks until one is settled: the prefetch holds them.
        assert receive_all(session, 10, 500) == []

        assert [{_, :ok}, {_, :ok}, {_, :ok}] =
                 Contract.settle(Source, session, Enum.map(messages, &{&1.handle, :ack}))

        assert Enum.map(receive_all(session, 10), & &1.id) == ["m4", "m5", "m6"]
        :ok = Contract.close(Source, session, :test)
      end

      test "ack and reject and retry settle at the broker", ctx do
        publish(ctx.queue, 1..3)
        {:ok, session} = open(ctx)
        [one, two, three] = receive_all(session, 3)

        assert [{_, :ok}, {_, :ok}, {_, :ok}] =
                 Contract.settle(Source, session, [
                   {one.handle, :ack},
                   {two.handle, {:reject, 60_000}},
                   {three.handle, {:retry, 300}}
                 ])

        # The retry comes back after its delay, delivered again.
        assert [again] = receive_all(session, 3, 5_000)
        assert again.id == three.id
        assert again.receive_count == 2
        assert again.attributes["rabbitmq.redelivered"] == "true"

        # The reject went to the dead-letter queue at once: RabbitMQ never
        # brings a rejected message back, so its delay is not waited.
        assert ["m2"] = get(ctx.queue <> ".dlq")

        # A handle settled once is gone.
        assert [{_, {:error, "gone", _}}] = Contract.settle(Source, session, [{one.handle, :ack}])
        :ok = Contract.close(Source, session, :test)
      end

      test "a lapsed hold goes back to the broker and an extended one does not", ctx do
        publish(ctx.queue, 1..2)
        {:ok, session} = open(ctx)
        [one, two] = receive_all(session, 2, 3_000, 1_000)

        assert [{_, :ok}] = Contract.extend(Source, session, [{two.handle, 10_000}])
        Process.sleep(2_000)

        assert [again] = receive_all(session, 3, 3_000)
        assert again.id == one.id
        assert again.receive_count == 2

        assert [{_, :ok}, {_, {:error, "gone", _}}] =
                 Contract.settle(Source, session, [{two.handle, :ack}, {one.handle, :ack}])

        :ok = Contract.close(Source, session, :test)
      end

      test "a close gives back what the source holds and a reopened source gets it again", ctx do
        publish(ctx.queue, 1..3)
        {:ok, session} = open(ctx)
        held = receive_all(session, 2)
        assert length(held) == 2

        :ok = Contract.close(Source, session, :test)

        # The old session's receive and settle are refused.
        assert {:error, "session_lost", _} = Contract.receive(Source, session, 1, 0, 1_000)

        assert [{_, {:error, "gone", _}}] =
                 Contract.settle(Source, session, [{hd(held).handle, :ack}])

        {:ok, session} = open(ctx)
        ids = session |> receive_all(3) |> Enum.map(& &1.id) |> Enum.sort()
        assert ids == ["m1", "m2", "m3"]
        :ok = Contract.close(Source, session, :test)
      end

      test "another trigger's open is refused while the source is in use and the same trigger's replaces it",
           ctx do
        publish(ctx.queue, 1..2)
        id = Ecto.UUID.generate()
        {:ok, session} = open(ctx, "orders", %{id: id})
        assert [_, _] = receive_all(session, 2)

        assert {:error, "source_busy", message} = open(ctx)
        assert message =~ id

        # The same trigger opening again (its runner reopening) takes it over,
        # and what the old session held comes again.
        {:ok, reopened} = open(ctx, "orders", %{id: id})
        assert {:error, "session_lost", _} = Contract.receive(Source, session, 1, 0, 1_000)
        assert ["m1", "m2"] = reopened |> receive_all(2) |> Enum.map(& &1.id) |> Enum.sort()
        :ok = Contract.close(Source, reopened, :test)

        # Closed, it is free for another.
        {:ok, other} = open(ctx)
        :ok = Contract.close(Source, other, :test)
      end

      test "a retry whose channel closed requeues nothing: each delivery comes again once", ctx do
        publish(ctx.queue, 1..2)
        {:ok, session} = open(ctx)
        [one, two] = session |> receive_all(2) |> Enum.sort_by(& &1.id)
        connections = consumer_connections(ctx.queue)

        retried = now()
        assert [{_, :ok}] = Contract.settle(Source, session, [{two.handle, {:retry, 4_000}}])

        # The broker drops the consumer's connection: it takes back both
        # deliveries, and the route's listener connects again on its next check
        # (Spring's monitorInterval, 10 s by default).
        close_connections(connections)

        assert wait_until(fn ->
                 match?(
                   [{_, {:error, "gone", _}}],
                   Contract.extend(Source, session, [{one.handle, 10_000}])
                 )
               end)

        again = session |> receive_all(2, 20_000) |> Enum.sort_by(& &1.id)
        assert Enum.map(again, & &1.id) == ["m1", "m2"]
        assert Enum.all?(again, &(&1.attributes["rabbitmq.redelivered"] == "true"))

        assert [{_, :ok}, {_, :ok}] =
                 Contract.settle(Source, session, Enum.map(again, &{&1.handle, :ack}))

        # The retry's timer has fired on the dead channel by now, and put
        # nothing back.
        Process.sleep(max(4_500 - (now() - retried), 0))
        assert receive_all(session, 2, 1_000) == []
        refute host_logs(ctx) =~ "could not requeue"
        :ok = Contract.close(Source, session, :test)
      end

      # The sweep would drop the dead deliveries before the receive meets them:
      # this host sweeps once a minute, so only the receive can.
      @tag sweep_ms: 60_000
      test "a receive waits past deliveries whose channel closed for the broker's redelivery",
           ctx do
        publish(ctx.queue, 1..3)
        {:ok, session} = open(ctx)
        [held] = receive_all(session, 1)
        connections = consumer_connections(ctx.queue)

        close_connections(connections)

        # The two left waiting died with the channel (an extend tells the held
        # one's, and sees no sweep). The receive waits for what the broker
        # delivers again rather than answering empty.
        assert wait_until(fn ->
                 match?(
                   [{_, {:error, "gone", _}}],
                   Contract.extend(Source, session, [{held.handle, 10_000}])
                 )
               end)

        again = session |> receive_all(3, 20_000) |> Enum.sort_by(& &1.id)
        assert Enum.map(again, & &1.id) == ["m1", "m2", "m3"]
        :ok = Contract.close(Source, session, :test)
      end

      test "a text body comes as it is and other bytes as they are", ctx do
        publish(ctx.queue, 1..1)
        publish_bytes(ctx.queue, "m2", <<0xFF, 0xFE, 0, 1, "ü"::utf8>>)
        {:ok, session} = open(ctx)

        assert [%{id: "m1", body: "msg 1"}, %{id: "m2", body: <<0xFF, 0xFE, 0, 1, "ü"::utf8>>}] =
                 session |> receive_all(2) |> Enum.sort_by(& &1.id)

        :ok = Contract.close(Source, session, :test)
      end

      test "a reload gives back what the source holds and its session is lost", ctx do
        publish(ctx.queue, 1..2)
        {:ok, session} = open(ctx)
        held = receive_all(session, 2)
        assert length(held) == 2

        assert {:ok, _catalogue} = Host.reload(session.member.pid)

        assert {:error, "session_lost", _} = Contract.receive(Source, session, 1, 0, 1_000)

        assert [{_, {:error, "gone", _}}] =
                 Contract.settle(Source, session, [{hd(held).handle, :ack}])

        {:ok, session} = open(ctx)
        assert session |> receive_all(2) |> Enum.map(& &1.id) |> Enum.sort() == ["m1", "m2"]
        :ok = Contract.close(Source, session, :test)
      end

      test "a member that restarted loses the session and its deliveries come again", ctx do
        publish(ctx.queue, 1..1)
        {:ok, session} = open(ctx)
        [held] = receive_all(session, 1)
        # A pulled source keeps the member's port; a pushed one only its process.
        old_port = Map.get(session.member, :port)

        :ok = Host.restart(session.member.pid)

        assert wait_until(fn ->
                 match?(
                   {:ok, [%{status: :ready, http_port: port}]}
                   when is_integer(port) and port != old_port,
                   CamelHostRun.status(Camel, "camel-source")
                 )
               end)

        assert {:error, "session_lost", _} = Contract.receive(Source, session, 1, 0, 1_000)

        assert [{_, {:error, "gone", _}}] =
                 Contract.settle(Source, session, [{held.handle, :ack}])

        :ok = Contract.close(Source, session, :test)

        {:ok, session} = open(ctx)
        assert [again] = receive_all(session, 1)
        assert again.id == held.id
        :ok = Contract.close(Source, session, :test)
      end

      test "any other consumer is settled by how its exchange completes", ctx do
        File.write!(Path.join(ctx.inbox, "a.txt"), "file a")
        File.write!(Path.join(ctx.inbox, "b.txt"), "file b")
        {:ok, session} = open(ctx, "files")

        messages = session |> receive_all(2, 5_000) |> Enum.sort_by(& &1.body)
        assert [%{body: "file a"} = a, %{body: "file b"} = b] = messages
        assert a.attributes["camel.component"] == "file"
        assert a.attributes["CamelFileName"] == "a.txt"

        assert [{_, :ok}, {_, :ok}] =
                 Contract.settle(Source, session, [{a.handle, :ack}, {b.handle, :reject}])

        # Done: the consumer moved it. Failed: the file consumer leaves it
        # where it was, and polls it again.
        assert wait_until(
                 fn -> File.exists?(Path.join([ctx.inbox, ".done", "a.txt"])) end,
                 10_000
               )

        assert [%{body: "file b"} = again] = receive_all(session, 1, 5_000)
        refute File.exists?(Path.join([ctx.inbox, ".done", "b.txt"]))

        assert [{_, :ok}] = Contract.settle(Source, session, [{again.handle, :ack}])

        assert wait_until(
                 fn -> File.exists?(Path.join([ctx.inbox, ".done", "b.txt"])) end,
                 10_000
               )

        :ok = Contract.close(Source, session, :test)
      end

      # (No comma in the name: it is in the tmp_dir the host loads routes from.)
      test "another consumer's reject waits its delay before the file is read again", ctx do
        File.write!(Path.join(ctx.inbox, "d.txt"), "file d")
        {:ok, session} = open(ctx, "files")
        assert [d] = receive_all(session, 1, 5_000)
        asked = System.monotonic_time(:millisecond)

        assert [{_, :ok}] = Contract.settle(Source, session, [{d.handle, {:reject, 1_500}}])

        # The route has no onException: the failed exchange leaves the file,
        # which the consumer (delay=100) reads again, but only after the delay.
        assert [%{body: "file d"} = again] = receive_all(session, 1, 5_000)
        assert System.monotonic_time(:millisecond) - asked >= 1_500

        assert [{_, :ok}] = Contract.settle(Source, session, [{again.handle, :ack}])
        :ok = Contract.close(Source, session, :test)
      end

      test "another consumer's delivery given back is not taken for done", ctx do
        File.write!(Path.join(ctx.inbox, "c.txt"), "file c")
        {:ok, session} = open(ctx, "files")
        assert [%{body: "file c"}] = receive_all(session, 1, 5_000)

        :ok = Contract.close(Source, session, :test)
        Process.sleep(300)
        assert File.exists?(Path.join(ctx.inbox, "c.txt"))
        refute File.exists?(Path.join([ctx.inbox, ".done", "c.txt"]))

        {:ok, session} = open(ctx, "files")
        assert [%{body: "file c"}] = receive_all(session, 1, 5_000)
        :ok = Contract.close(Source, session, :test)
      end

      test "a route that acks on arrival is refused at open", ctx do
        assert {:error, "invalid_config", message} = open(ctx, "auto")
        assert message =~ "acknowledgeMode=MANUAL"
      end

      test "an unknown source and a host that is not the tenant's are refused at open", ctx do
        assert {:error, "invalid_config", message} = open(ctx, "nope")
        assert message =~ "alternera:source:nope"

        {:ok, opts} = Contract.init(Source, %{"host" => "other", "source" => "orders"})

        context =
          Triggers.context(
            %{
              tenant_id: ctx.tenant.id,
              proxy_user_id: nil,
              source: "camel",
              source_settings: %{}
            },
            Camel,
            [],
            @capabilities
          )

        assert {:error, "invalid_config", "the tenant has no Camel host other"} =
                 Contract.open(Source, opts, context)
      end
    end
  end

  # A pulled delivery waits on the host until a receive; a pushed one is
  # held in the inbox, so only a pulled source has a delivery left waiting.
  test "a delivery that waits past maxParkedMs closes the session and comes again", ctx do
    publish(ctx.queue, 1..1)
    {:ok, session} = open(ctx, "brief")

    # Parked at once (the prefetch), never received: the sweep closes the
    # session rather than requeue it one by one.
    Process.sleep(2_500)
    assert {:error, "session_lost", _} = Contract.receive(Source, session, 1, 0, 1_000)

    {:ok, session} = open(ctx)
    assert [again] = receive_all(session, 1)
    assert again.id == "m1"
    :ok = Contract.close(Source, session, :test)
  end

  # A file consumer handed to a thread pool parks as fast as it reads:
  # nothing but maxParked bounds it, and maxParkedMs gives back one
  # delivery at a time, the session kept.
  test "a consumer no prefetch bounds parks at most maxParked and gives back the rest", ctx do
    burst = Path.join(ctx.inbox, "burst")
    for n <- 1..6, do: File.write!(Path.join(burst, "#{n}.txt"), "file #{n}")
    {:ok, session} = open(ctx, "burst")

    # Never received: two park, the rest go back as they come, and the two
    # go back once they waited past maxParkedMs.
    assert wait_until(
             fn ->
               logs = host_logs(ctx)

               logs =~ "gave a delivery back at once: 2 (its maxParked) are parked" and
                 logs =~ "that waited past maxParkedMs 1000"
             end,
             15_000
           ),
           "the host never gave the burst back: #{host_logs(ctx)}"

    # The session lives on, and every file is read again until done.
    assert wait_until(
             fn ->
               {:ok, messages} = Contract.receive(Source, session, 10, 500, 30_000)
               assert length(messages) <= 2
               Contract.settle(Source, session, Enum.map(messages, &{&1.handle, :ack}))
               match?({:ok, [_, _, _, _, _, _]}, File.ls(Path.join(burst, ".done")))
             end,
             20_000
           )

    :ok = Contract.close(Source, session, :test)
  end

  # Pushed, nothing waits past maxParkedMs for a receive: a delivery that
  # waits on the host waits for the trigger's credit, behind runs under
  # way, and giving it back would fail it unrun.
  @tag delivery: "push"
  test "a pushing source's backlog waits past maxParkedMs and is not given back", ctx do
    burst = Path.join(ctx.inbox, "burst")
    for n <- 1..6, do: File.write!(Path.join(burst, "#{n}.txt"), "file #{n}")
    # max_parallel 1, batch 1: two at once; maxParked 2 parks no more.
    {:ok, session} = open(ctx, "burst", %{max_parallel: 1, batch_size: 1})

    assert [_, _] = first = receive_all(session, 2)
    # The rest wait past maxParkedMs (1000) behind those two.
    Process.sleep(2_000)
    refute host_logs(ctx) =~ "that waited past maxParkedMs"

    assert [{_, :ok}, {_, :ok}] =
             Contract.settle(Source, session, Enum.map(first, &{&1.handle, :ack}))

    assert wait_until(
             fn ->
               {:ok, messages} = Contract.receive(Source, session, 2, 500, 30_000)
               Contract.settle(Source, session, Enum.map(messages, &{&1.handle, :ack}))
               match?({:ok, [_, _, _, _, _, _]}, File.ls(Path.join(burst, ".done")))
             end,
             20_000
           )

    :ok = Contract.close(Source, session, :test)
  end

  # The user page's example: an onException that sets a rejected message
  # aside and leaves a given-back one for the consumer to read again.
  @tag delivery: "push"
  test "a route's onException sets a reject aside; a given-back message stays to be read again",
       ctx do
    picky = Path.join(ctx.inbox, "picky")
    File.write!(Path.join(picky, "bad.txt"), "bad")
    {:ok, session} = open(ctx, "picky")
    assert [bad] = receive_all(session, 1)
    assert [{_, :ok}] = Contract.settle(Source, session, [{bad.handle, :reject}])

    assert wait_until(
             fn -> File.exists?(Path.join([ctx.inbox, "rejected", "bad.txt"])) end,
             10_000
           )

    File.write!(Path.join(picky, "later.txt"), "later")
    assert [later] = receive_all(session, 1)
    assert later.body == "later"
    :ok = Contract.close(Source, session, :test)

    # Given back by the close: not set aside, and still there to be read.
    refute File.exists?(Path.join([ctx.inbox, "rejected", "later.txt"]))
    assert File.exists?(Path.join(picky, "later.txt"))
  end

  # A host that serves no HTTP: every call is a frame in msgpack, the
  # pushed messages JSON.
  @tag protocol: :msgpack
  @tag delivery: "push"
  test "a msgpack host pushes and settles over its frames", ctx do
    File.write!(Path.join(ctx.inbox, "one.txt"), "file one")
    {:ok, session} = open(ctx, "files")

    assert [message] = receive_all(session, 1)
    assert message.body == "file one"
    assert message.attributes["camel.component"] == "file"
    assert [{_, :ok}] = Contract.extend(Source, session, [{message.handle, 30_000}])
    assert [{_, :ok}] = Contract.settle(Source, session, [{message.handle, :ack}])

    assert wait_until(fn -> File.exists?(Path.join([ctx.inbox, ".done", "one.txt"])) end, 10_000)
    :ok = Contract.close(Source, session, :test)
  end

  ## A trigger's runner on a pushing source

  test "a pushing source's trigger runs the pipeline once per message and acks each", ctx do
    publish(ctx.queue, 1..5)

    trigger =
      consumer!(ctx, [%{"id" => "return", "plugin" => "return", "settings" => %{"value" => "ok"}}])

    run_until(trigger, fn state -> state.acked == 5 end)

    state = state(trigger.id)
    assert {state.received, state.acked, state.retried, state.rejected} == {5, 5, 0, 0}
    assert state.polls > 0
    assert get(ctx.queue) == []
  end

  # Camel settles a reject itself (`settles_reject`), so the runner hands
  # it the reject, not a retry (`Verdict.settle_as/4`): RabbitMQ sends the
  # message to the queue's dead-letter exchange at once.
  test "a pushing source's message whose run fails with a 4xx is rejected to the dead-letter queue",
       ctx do
    publish(ctx.queue, 1..1)

    trigger =
      consumer!(ctx, [
        %{
          "id" => "refuse",
          "plugin" => "fail",
          "settings" => %{"type" => "bad_request", "message" => "not this one", "status" => 400}
        }
      ])

    {:ok, pid} = Runner.start_link({trigger, 2})
    assert wait_until(fn -> state(trigger.id).rejected == 1 end, 30_000)
    assert wait_until(fn -> get(ctx.queue <> ".dlq") == ["m1"] end, 10_000)

    # It does not come back: a retry would run it again within the
    # reject's one-second floor.
    Process.sleep(2_000)
    ref = Process.monitor(pid)
    Runner.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000

    state = state(trigger.id)
    assert {state.received, state.acked, state.retried, state.rejected} == {1, 0, 0, 1}
    assert [%{"message_id" => "m1", "verdict" => "reject"}] = state.last_runs
    assert get(ctx.queue) == []
  end

  defp consumer!(ctx, steps) do
    user = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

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
        proxy_user_id: user.id,
        mode: :source,
        source: "camel",
        source_settings: %{"host" => "camel-source", "source" => "orders", "delivery" => "push"},
        record_runs: false,
        max_parallel: 2,
        timeout_ms: 30_000
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp run_until(trigger, check) do
    {:ok, pid} = Runner.start_link({trigger, 2})

    assert wait_until(fn -> check.(state(trigger.id)) end, 30_000),
           "the consumer never got there: #{inspect(state(trigger.id))}"

    ref = Process.monitor(pid)
    Runner.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000
  end

  defp state(trigger_id) do
    case Ash.get(TriggerState, trigger_id, authorize?: false) do
      {:ok, state} -> state
      {:error, _not_yet} -> %{acked: 0, rejected: 0}
    end
  end

  test "the calls are recorded in the trigger's trace with an empty receive left out at messages",
       ctx do
    publish(ctx.queue, 1..1)
    trigger_id = Ecto.UUID.generate()
    {:ok, session} = open(ctx, "orders", %{id: trigger_id, record_source_calls: :messages})

    [message] = receive_all(session, 1)
    assert receive_all(session, 1, 200) == []
    [{_, :ok}] = Contract.settle(Source, session, [{message.handle, :ack}])
    :ok = Contract.close(Source, session, :test)

    paths = recorded_paths(ctx.tenant, Triggers.trace_id(trigger_id), 4)

    assert paths == [
             "/sources/orders/open",
             "/sources/orders/receive",
             "/sources/orders/settle",
             "/sources/orders/close"
           ]
  end

  test "empty_receive? tells a receive that brought nothing" do
    request = %{
      method: "POST",
      url: "http://h.t.camel.internal:1/sources/orders/receive",
      headers: []
    }

    assert Source.empty_receive?(request, %{
             status: 200,
             headers: [],
             body: ~s({"messages":[],"parked":0})
           })

    refute Source.empty_receive?(request, %{status: 200, headers: [], body: ~s({"messages":[{}]})})

    refute Source.empty_receive?(request, %{status: 409, headers: [], body: ~s({"messages":[]})})

    refute Source.empty_receive?(
             %{request | url: "http://h.t.camel.internal:1/sources/orders/settle"},
             %{
               status: 200,
               headers: [],
               body: ~s({"messages":[]})
             }
           )
  end

  ## The recording

  defp recorded_paths(tenant, trace_id, count, attempts \\ 150) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT url FROM http_exchanges WHERE tenant_id = $1 AND trace_id = $2 ORDER BY requested_at",
        [Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(trace_id)]
      )

    paths = Enum.map(rows, fn [url] -> URI.parse(url).path end)

    if length(paths) >= count or attempts == 0 do
      paths
    else
      Process.sleep(20)
      recorded_paths(tenant, trace_id, count, attempts - 1)
    end
  end

  ## RabbitMQ's management API

  defp rabbit_host, do: System.get_env("RABBITMQ_HOST", "127.0.0.1")
  defp user, do: System.get_env("RABBITMQ_USER", "alternera")
  defp password, do: System.get_env("RABBITMQ_PASSWORD", "alternera")

  defp declare(queue) do
    {201, _} = api(:put, "/api/queues/%2F/#{queue}.dlq", %{"durable" => true})

    {201, _} =
      api(:put, "/api/queues/%2F/#{queue}", %{
        "durable" => true,
        "arguments" => %{
          "x-dead-letter-exchange" => "",
          "x-dead-letter-routing-key" => queue <> ".dlq"
        }
      })
  end

  defp delete(queue) do
    api(:delete, "/api/queues/%2F/#{queue}", nil)
    api(:delete, "/api/queues/%2F/#{queue}.dlq", nil)
  end

  defp publish(queue, range) do
    for i <- range do
      {200, %{"routed" => true}} =
        api(:post, "/api/exchanges/%2F/amq.default/publish", %{
          "routing_key" => queue,
          "payload" => "msg #{i}",
          "payload_encoding" => "string",
          "properties" => %{
            "message_id" => "m#{i}",
            "timestamp" => System.os_time(:second),
            "headers" => %{"origin" => "test"}
          }
        })
    end
  end

  defp publish_bytes(queue, id, bytes) do
    {200, %{"routed" => true}} =
      api(:post, "/api/exchanges/%2F/amq.default/publish", %{
        "routing_key" => queue,
        "payload" => Base.encode64(bytes),
        "payload_encoding" => "base64",
        "properties" => %{"message_id" => id}
      })
  end

  # The connections with a consumer on `queue`, once the management API
  # lists one (a few seconds after it starts).
  defp consumer_connections(queue) do
    names = fn ->
      {200, %{"consumer_details" => consumers}} = api(:get, "/api/queues/%2F/#{queue}", nil)
      # A consumer listed before its channel's details has no name yet.
      consumers
      |> Enum.map(&get_in(&1, ["channel_details", "connection_name"]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    end

    assert wait_until(fn -> names.() != [] end, 20_000)
    names.()
  end

  # Closes each connection at the broker.
  defp close_connections(names) do
    for name <- names do
      {204, _} =
        api(:delete, "/api/connections/" <> URI.encode(name, &URI.char_unreserved?/1), nil)
    end
  end

  # What the host's members wrote (each its own `host-<n>.log`).
  defp host_logs(ctx) do
    ctx.log
    |> Path.dirname()
    |> Path.join("host-*.log")
    |> Path.wildcard()
    |> Enum.map_join(&File.read!/1)
  end

  # The ids of what `queue` holds, taken off it.
  defp get(queue) do
    {200, messages} =
      api(:post, "/api/queues/%2F/#{queue}/get", %{
        "count" => 50,
        "ackmode" => "ack_requeue_false",
        "encoding" => "auto"
      })

    Enum.map(messages, & &1["properties"]["message_id"])
  end

  defp api(method, path, body) do
    url = String.to_charlist("http://#{rabbit_host()}:15672" <> path)
    auth = ~c"Basic " ++ String.to_charlist(Base.encode64("#{user()}:#{password()}"))
    headers = [{~c"authorization", auth}]

    request =
      if body,
        do: {url, headers, ~c"application/json", Jason.encode!(body)},
        else: {url, headers}

    {:ok, {{_, status, _}, _headers, answer}} =
      :httpc.request(method, request, [], body_format: :binary)

    {status,
     case Jason.decode(answer) do
       {:ok, json} -> json
       {:error, _} -> answer
     end}
  end

  defp wait_until(fun, timeout \\ 60_000), do: wait_until(fun, now() + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
