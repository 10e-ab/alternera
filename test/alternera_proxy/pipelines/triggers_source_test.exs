defmodule AlterneraProxy.Pipelines.TriggersSourceTest.CallingSource do
  @moduledoc false
  # A source whose receive makes one outbound call, as a queue plugin's
  # does, with the context's time: what the call carries is what the test
  # reads.
  @behaviour AlterneraProxy.Plugin.Provisional.Source

  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Plugin.Secret

  @impl true
  def source_schema do
    [
      %{key: "queue_url", type: :string, required: true, description: "The queue."},
      %{key: "key", type: :string, required: false, description: "A key.", reveal: true}
    ]
  end

  @impl true
  def source_init(%{"queue_url" => url} = settings) when is_binary(url),
    do: {:ok, %{url: url, key: settings["key"]}}

  def source_init(_settings), do: {:error, ["queue_url is required"]}

  @impl true
  def capabilities(_opts),
    do: %{max_batch: 10, max_wait_ms: 20_000, max_hold_ms: 43_200_000}

  @impl true
  def open(opts, context) do
    case opts.key && Secret.reveal(context, "key", opts.key) do
      {:error, message} -> {:error, "auth_failed", message}
      {:ok, secret} -> {:ok, %{url: opts.url, context: context, key: secret}}
      nil -> {:ok, %{url: opts.url, context: context, key: nil}}
    end
  end

  @impl true
  def receive(%{url: url, context: context, key: key}, _max, _wait, _hold) do
    headers = if key, do: [{"x-signed", "with-#{byte_size(Secret.value(key))}-bytes"}], else: []

    case Outbound.call(
           context,
           %{method: "POST", url: url, headers: headers},
           as: {:proxy_user, context.proxy_user_id}
         ) do
      {:ok, %{body: body}} -> {:ok, [%{id: "m-1", handle: "h-1", body: body}]}
      {:error, type, message} -> {:error, type, message}
      {:error, type, message, _details} -> {:error, type, message}
    end
  end

  @impl true
  def settle(_session, verdicts),
    do: {:ok, Enum.map(verdicts, fn {handle, _verdict} -> {handle, :ok} end)}

  @impl true
  def close(_session, _reason), do: :ok
end

defmodule AlterneraProxy.Pipelines.TriggersSourceTest do
  @moduledoc """
  A message source opened by the proxy (`Pipelines.Triggers.Source`): its
  settings resolved from the tenant's variables, its secret revealed, its
  calls made as the trigger's proxy user and unrecorded, with no exchange
  around them.

  async: false — the forward side is stubbed through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]
  import AlterneraProxy.TenantVarFixtures
  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Triggers.Source
  alias AlterneraProxy.Pipelines.TriggersSourceTest.CallingSource
  alias AlterneraProxy.Plugin.Test.MemorySource
  alias AlterneraProxy.Plugins.Sqs

  @user "0192f0c4-0000-7000-8000-000000000001"

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers") || [self()]
      send(test, {:called, call})
      {:ok, %{status: 200, headers: [], body: "the body", exchange_id: "call-1"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    raise_module_level(Source, :warning)
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    create_variable(tenant.id, "QUEUE_HOST", "queue.example")
    create_variable(tenant.id, "QUEUE_KEY", "s3cr3t-value", secret: true)
    %{tenant: tenant}
  end

  defp spec(tenant, settings),
    do: %{tenant_id: tenant.id, proxy_user_id: @user, source: "sqs", source_settings: settings}

  describe "available/0 and schema/1" do
    test "list the plugins that offer a source, by name, and read a source's settings" do
      available = Source.available()

      assert {"memory_queue", "Memory queue"} in available
      assert {"sqs", "Amazon SQS"} in available
      assert available == Enum.sort_by(available, fn {_id, name} -> String.downcase(name) end)

      assert {:ok, fields} = Source.schema("memory_queue")
      assert Enum.map(fields, & &1.key) == ["queue", "max_hold_ms", "extend_hold"]
      assert {:ok, [%{key: "queue_url"} | _]} = Source.schema("sqs")
      assert {:error, _message} = Source.schema("no_such_source")
    end
  end

  describe "fetch/1 and check/2" do
    test "a plugin that is not installed, or offers no source, is refused" do
      assert {:error, message} = Source.fetch("no-such-plugin")
      assert message =~ "no plugin"

      assert {:error, message} = Source.fetch("request")
      assert message =~ "cannot be a trigger's source"

      assert {:error, [message]} = Source.check("request", %{})
      assert message =~ "cannot be a trigger's source"
    end

    test "Anypoint MQ offers one, its settings named by the source" do
      assert {:ok, AlterneraProxy.Plugins.AnypointMq, AlterneraProxy.Plugins.AnypointMq.Source} =
               Source.fetch("anypoint_mq")

      assert {"anypoint_mq", "Anypoint MQ"} in Source.available()

      assert {:ok, fields} = Source.schema("anypoint_mq")

      assert Enum.map(fields, & &1.key) ==
               ~w(broker_url organization_id environment_id destination)

      settings = %{
        "broker_url" => "{{MQ_BROKER}}",
        "organization_id" => "{{MQ_ORG}}",
        "environment_id" => "{{MQ_ENV}}",
        "destination" => "orders"
      }

      assert {:ok, %{max_batch: 10, max_hold_ms: 43_200_000}} =
               Source.check("anypoint_mq", settings)

      assert {:error, messages} = Source.check("anypoint_mq", %{})
      assert Enum.any?(messages, &(&1 =~ "destination is required"))
    end

    test "SQS offers one: its settings are checked, and answer its capabilities" do
      assert {:ok, Sqs, AlterneraProxy.Plugins.Sqs.Source} = Source.fetch("sqs")

      settings = %{
        "queue_url" => "{{ORDERS_QUEUE_URL}}",
        "access_key_id" => "{{AWS_ACCESS_KEY_ID}}",
        "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}"
      }

      assert {:ok, %{max_batch: 10, max_hold_ms: 43_200_000}} = Source.check("sqs", settings)

      assert {:error, [message]} = Source.check("sqs", Map.delete(settings, "access_key_id"))
      assert message =~ "Amazon SQS: access_key_id is required"
    end

    test "opening a source that does not exist fails invalid_config, logged", %{tenant: tenant} do
      log =
        capture_log(fn ->
          assert {:error, "invalid_config", _message} =
                   Source.open(%{spec(tenant, %{}) | source: "no-such-plugin"})
        end)

      assert log =~ "could not open the source"
    end
  end

  describe "a source opened by the proxy" do
    test "gets its settings resolved and its secret revealed, and calls as the proxy user, unrecorded",
         %{tenant: tenant} do
      settings = %{"queue_url" => "https://{{QUEUE_HOST}}/q", "key" => "{{secret.QUEUE_KEY}}"}

      assert {:ok, opened} = Source.open(Sqs, CallingSource, spec(tenant, settings))
      assert opened.label == "Amazon SQS"
      assert opened.capabilities.max_batch == 10

      assert {:ok, [%{id: "m-1", body: "the body", attributes: %{}}]} =
               Source.receive(opened, 5, 30_000)

      assert_received {:called, call}
      assert call.url == "https://queue.example/q"
      assert call.proxy_user_id == @user
      assert call.tenant_id == tenant.id
      assert call.record_exchange == false
      assert call.parent_exchange_id == nil
      assert call.depth == 1
      # The call outlasts the source's longest wait (20 s) with time to spare.
      assert call.timeout_ms > 20_000
      # The secret signed the call in-process; its value was never sent.
      assert {"x-signed", "with-12-bytes"} in call.headers
      refute inspect(call) =~ "s3cr3t-value"

      assert Source.settle(opened, [{"h-1", :ack}]) == [{"h-1", :ok}]
      assert Source.close(opened, :normal) == :ok
    end

    test "a variable the tenant does not define fails the open, naming it", %{tenant: tenant} do
      log =
        capture_log(fn ->
          assert {:error, "invalid_config", message} =
                   Source.open(
                     Sqs,
                     CallingSource,
                     spec(tenant, %{"queue_url" => "https://{{NOPE}}/q"})
                   )

          assert message =~ "queue_url"
          assert message =~ "NOPE"
        end)

      assert log =~ "could not open the source Amazon SQS"
    end

    test "a secret outside a revealed field is refused before the source sees it", %{
      tenant: tenant
    } do
      capture_log(fn ->
        assert {:error, "invalid_config", message} =
                 Source.open(
                   Sqs,
                   CallingSource,
                   spec(tenant, %{"queue_url" => "{{secret.QUEUE_KEY}}"})
                 )

        assert message =~ "secret"
      end)
    end

    test "receive asks for no more than the source's batch and hold", %{tenant: tenant} do
      name = "host-#{System.unique_integer([:positive])}"
      {:ok, _pid} = MemorySource.start_queue(name)
      for n <- 1..12, do: MemorySource.push(name, "#{n}")

      assert {:ok, opened} =
               Source.open(Sqs, MemorySource, spec(tenant, %{"queue" => name}))

      assert {:ok, messages} = Source.receive(opened, 50, 999_999_999)
      assert length(messages) == 10

      assert {:ok, [_, _]} = Source.receive(opened, 50, 1_000)
      MemorySource.fail_next(name, :settle, "connection", "away")

      log =
        capture_log(fn ->
          assert [{_, {:error, "connection", "away"}}] =
                   Source.settle(opened, [{hd(messages).handle, :ack}])
        end)

      assert log =~ "could not settle 1 message: connection: away"
    end

    test "receive waits the trigger's wait, at most the source's longest", %{tenant: tenant} do
      name = "host-#{System.unique_integer([:positive])}"
      {:ok, _pid} = MemorySource.start_queue(name)
      {:ok, opened} = Source.open(Sqs, MemorySource, spec(tenant, %{"queue" => name}))

      # The memory source's longest wait is 1000 ms.
      {short, {:ok, []}} =
        :timer.tc(fn -> Source.receive(opened, 1, 1_000, 100) end, :millisecond)

      assert short < 900

      {capped, {:ok, []}} =
        :timer.tc(fn -> Source.receive(opened, 1, 1_000, 60_000) end, :millisecond)

      assert capped >= 1_000 and capped < 5_000
    end

    test "a failure of the whole settle is logged once, with its count", %{tenant: tenant} do
      name = "host-#{System.unique_integer([:positive])}"
      {:ok, _pid} = MemorySource.start_queue(name)
      for n <- 1..3, do: MemorySource.push(name, "#{n}")
      {:ok, opened} = Source.open(Sqs, MemorySource, spec(tenant, %{"queue" => name}))
      {:ok, messages} = Source.receive(opened, 3, 1_000)
      MemorySource.fail_next(name, :settle, "connection", "away")

      log =
        capture_log(fn ->
          Source.settle(opened, Enum.map(messages, &{&1.handle, :ack}))
        end)

      assert log =~ "could not settle 3 messages: connection: away"
      assert length(String.split(log, "could not settle")) == 2
    end

    test "receive asks for at least one message", %{tenant: tenant} do
      name = "host-#{System.unique_integer([:positive])}"
      {:ok, _pid} = MemorySource.start_queue(name)
      {:ok, opened} = Source.open(Sqs, MemorySource, spec(tenant, %{"queue" => name}))

      assert_raise FunctionClauseError, fn -> Source.receive(opened, 0, 1_000) end
      assert_raise FunctionClauseError, fn -> Source.receive(opened, 1, 0) end
    end
  end
end
