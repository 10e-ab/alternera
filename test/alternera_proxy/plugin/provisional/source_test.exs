defmodule AlterneraProxy.Plugin.Provisional.SourceTest.Broken do
  @moduledoc false
  # A source that answers each callback with what the test put in the
  # process dictionary under the callback's name, or raises, throws or
  # exits when that is `:raise`, `:throw` or `:exit`. Its settle sends the
  # verdicts it was given to the test.
  @behaviour AlterneraProxy.Plugin.Provisional.Source

  @impl true
  def source_schema do
    answer(:source_schema, [
      %{key: "name", type: :string, required: false, description: "A name."},
      %{key: "secret", type: :string, required: false, description: "A key.", reveal: true}
    ])
  end

  @impl true
  def source_init(settings), do: answer(:source_init, {:ok, settings})
  @impl true
  def capabilities(_opts),
    do:
      answer(:capabilities, %{
        max_batch: 10,
        max_wait_ms: 20_000,
        max_hold_ms: 60_000
      })

  @impl true
  def open(_opts, _context), do: answer(:open, {:ok, :session})
  @impl true
  def receive(_session, _max, _wait, _hold), do: answer(:receive, {:ok, []})
  @impl true
  def settle(_session, verdicts) do
    send(self(), {:settle, verdicts})
    answer(:settle, {:ok, []})
  end

  @impl true
  def close(_session, _reason), do: answer(:close, :ok)

  defp answer(callback, default) do
    case Process.get({__MODULE__, callback}, default) do
      :raise -> raise "#{callback} broke"
      :throw -> throw({callback, :thrown})
      :exit -> exit({callback, :exited})
      answer -> answer
    end
  end
end

defmodule AlterneraProxy.Plugin.Provisional.SourceTest.BrokenPlugin do
  @moduledoc false
  # A plugin whose source/0 raises.
  def source, do: raise("source broke")
end

defmodule AlterneraProxy.Plugin.Provisional.SourceTest do
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  import AlterneraProxy.LogLevelHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Plugin.Provisional.Source
  alias AlterneraProxy.Plugin.Provisional.SourceTest.Broken
  alias AlterneraProxy.Plugin.Provisional.SourceTest.BrokenPlugin
  alias AlterneraProxy.Plugin.Test.MemorySource

  source_contract(MemorySource,
    settings: [%{"queue" => "orders"}],
    broker: :broker
  )

  @doc false
  # The broker the contract's tests open: a fresh queue per call.
  def broker(state) do
    name = "contract-#{System.unique_integer([:positive])}"
    {:ok, _pid} = MemorySource.start_queue(name)

    case state do
      :messages -> MemorySource.push(name, ~s({"n": 1}), %{"kind" => "order"})
      :empty -> :ok
      :failing -> MemorySource.fail_next(name, :receive, "connection", "the broker is away")
    end

    {%{"queue" => name}, %{}}
  end

  setup do
    # The test environment logs nothing; the wrappers' tests read the errors.
    raise_module_level(Source, :error)
  end

  defp put(callback, answer), do: Process.put({Broken, callback}, answer)

  defp queue do
    name = "q-#{System.unique_integer([:positive])}"
    {:ok, _pid} = MemorySource.start_queue(name)
    {:ok, session} = MemorySource.open(%{queue: name}, %{})
    {name, session}
  end

  describe "of/1" do
    test "a plugin without source/0 offers none" do
      assert Source.of(AlterneraProxy.Plugins.Request) == :none
      assert Source.of(NoSuchModule) == :none
    end

    test "a module that implements every callback is a source" do
      assert Source.source?(MemorySource)
      assert Source.source?(Broken)
      refute Source.source?(Enum)
    end

    test "a plugin whose source/0 raises offers none, logged" do
      log = capture_log(fn -> assert Source.of(BrokenPlugin) == :none end)
      assert log =~ "source broke"
    end
  end

  describe "empty_receive?/3" do
    @get %{method: "GET", url: "http://broker.test/q/receive", headers: []}

    test "a source without the optional callback has every call recorded" do
      refute Source.empty_receive?(MemorySource, @get, %{status: 200, headers: [], body: "[]"})
      assert Source.source?(MemorySource)
    end

    test "asks the source that has it" do
      source = AlterneraProxy.Test.SourceRecordingPlugin.Source
      assert Source.empty_receive?(source, @get, %{status: 200, headers: [], body: "[]"})
      refute Source.empty_receive?(source, @get, %{status: 200, headers: [], body: "[1]"})
    end

    test "a check that raises records the call, logged" do
      source = AlterneraProxy.Test.SourceRecordingPlugin.Source
      raises = %{@get | url: "http://broker.test/q/receive-raises"}

      log =
        capture_log(fn ->
          refute Source.empty_receive?(source, raises, %{status: 200, headers: [], body: "[]"})
        end)

      assert log =~ "a broken check"
    end
  end

  describe "init/2" do
    test "passes settings the schema names to the source" do
      assert Source.init(Broken, %{"name" => "{{QUEUE_NAME}}", "secret" => "{{secret.KEY}}"}) ==
               {:ok, %{"name" => "{{QUEUE_NAME}}", "secret" => "{{secret.KEY}}"}}
    end

    test "refuses an unknown key, an exchange reference, and a secret outside a revealed field" do
      assert {:error, [message]} = Source.init(Broken, %{"other" => "x"})
      assert message =~ "not a setting"

      assert {:error, [message]} = Source.init(Broken, %{"name" => "q-${request.path}"})
      assert message =~ "outside any exchange"

      assert {:error, [message]} = Source.init(Broken, %{"name" => "{{secret.KEY}}"})
      assert message =~ "secret reference"

      # A revealed field is revealed as written: one secret reference, or nothing.
      for value <- ["a{{secret.KEY}}", "{{KEY}}", "plain text", "{{secret.A}}{{secret.B}}"] do
        assert {:error, [message]} = Source.init(Broken, %{"secret" => value}), value
        assert message =~ "one tenant secret reference"
      end

      assert {:error, [_]} = Source.init(Broken, %{"secret" => "${vars.key}"})
      assert {:error, [_]} = Source.init(Broken, "settings")
    end

    test "a source_init that raises, throws, exits or answers wrongly is an error, logged" do
      log =
        capture_log(fn ->
          put(:source_init, :raise)
          assert {:error, [message]} = Source.init(Broken, %{})
          assert message =~ "source_init raised source_init broke"

          put(:source_init, :throw)
          assert {:error, [message]} = Source.init(Broken, %{})
          assert message =~ ":thrown"

          put(:source_init, :exit)
          assert {:error, [message]} = Source.init(Broken, %{})
          assert message =~ ":exited"

          put(:source_init, {:ok, self()})
          assert {:error, [message]} = Source.init(Broken, %{})
          assert message =~ "not plain data"

          put(:source_init, :what)
          assert {:error, [_]} = Source.init(Broken, %{})
        end)

      for logged <- ["source_init broke", ":thrown", ":exited", "not plain data", ":what"],
          do: assert(log =~ logged)
    end

    test "a schema that raises refuses the settings and reveals nothing, logged" do
      put(:source_schema, :raise)

      log =
        capture_log(fn ->
          assert Source.reveal_keys(Broken) == []
          assert {:error, [message]} = Source.init(Broken, %{})
          assert message =~ "source_schema broke"
        end)

      assert log =~ "source_schema broke"
    end

    test "settings holding a compiled regex are not plain data" do
      put(:source_init, {:ok, %{pattern: ~r/x/}})
      capture_log(fn -> assert {:error, [_]} = Source.init(Broken, %{}) end)
      refute Source.plain_data?(~r/x/)
      assert Source.plain_data?(%{range: 1..3, list: [1, "a", :b]})
    end
  end

  describe "the wrappers" do
    test "capabilities are checked" do
      assert {:ok, %{max_hold_ms: 60_000, settles_reject: false}} =
               Source.capabilities(Broken, %{})

      # Only a literal true settles rejects at the source.
      put(:capabilities, %{max_batch: 1, max_wait_ms: 1, max_hold_ms: 1, settles_reject: true})
      assert {:ok, %{settles_reject: true}} = Source.capabilities(Broken, %{})
      put(:capabilities, %{max_batch: 1, max_wait_ms: 1, max_hold_ms: 1, settles_reject: "yes"})
      assert {:ok, %{settles_reject: false}} = Source.capabilities(Broken, %{})

      put(:capabilities, %{max_batch: 0, max_wait_ms: 1, max_hold_ms: 1})

      log =
        capture_log(fn ->
          assert {:error, _message} = Source.capabilities(Broken, %{})
          put(:capabilities, :throw)
          assert {:error, message} = Source.capabilities(Broken, %{})
          assert message =~ ":thrown"
        end)

      assert log =~ "max_batch: 0"
      assert log =~ ":thrown"
    end

    test "a callback that raises is a source_failed error, logged" do
      for callback <- [:open, :receive] do
        put(callback, :raise)

        log =
          capture_log(fn ->
            result =
              case callback do
                :open -> Source.open(Broken, %{}, %{})
                :receive -> Source.receive(Broken, :session, 1, 0, 1_000)
              end

            assert {:error, "source_failed", message} = result
            assert message =~ "#{callback} broke"
          end)

        assert log =~ "#{callback} broke"
      end
    end

    test "receive drops a message that is not one, fills the optional keys and keeps at most max" do
      good = %{id: "1", handle: "h1", body: "a"}
      bad = %{id: "2", handle: self(), body: "b"}
      third = %{id: "3", handle: "h3", body: "c", attributes: %{"k" => "v"}, receive_count: 2}

      put(
        :receive,
        {:ok,
         [
           good,
           bad,
           third,
           %{id: "4", handle: "h4", body: "d"},
           %{id: "5", handle: "h5", body: "e"}
         ]}
      )

      log =
        capture_log(fn ->
          assert {:ok, [first, second]} = Source.receive(Broken, :session, 2, 0, 1_000)

          assert first ==
                   %{good | id: "1"}
                   |> Map.merge(%{attributes: %{}, receive_count: nil, sent_at: nil})

          assert second.id == "3" and second.receive_count == 2
        end)

      assert log =~ "handle is not plain data"
      # What came past max goes back to the queue at once, logged.
      assert_received {:settle, [{"h4", {:retry, 0}}, {"h5", {:retry, 0}}]}
      assert log =~ "delivered 4 messages for at most 2; 2 released at once"
    end

    test "settle answers every handle given, in order" do
      put(:settle, {:ok, [{"b", :ok}]})

      log =
        capture_log(fn ->
          assert Source.settle(Broken, :session, [{"a", :ack}, {"b", :ack}]) == [
                   {"a", {:error, "unsettled", "the source gave no answer for this message"}},
                   {"b", :ok}
                 ]

          put(:settle, {:error, "connection", "away"})

          assert Source.settle(Broken, :session, [{"a", :ack}, {"b", {:retry, 0}}]) == [
                   {"a", {:error, "connection", "away"}},
                   {"b", {:error, "connection", "away"}}
                 ]

          put(:settle, :raise)

          assert [{"a", {:error, "source_failed", _}}] =
                   Source.settle(Broken, :session, [{"a", :ack}])
        end)

      assert log =~ "settle broke"
      assert Source.settle(Broken, :session, []) == []
    end

    test "settle logs answer entries that are not answers and leaves their handles unsettled" do
      put(:settle, {:ok, [{"a", :done}, :nonsense, {"b", :ok}]})

      log =
        capture_log(fn ->
          assert [{"a", {:error, "unsettled", _}}, {"b", :ok}] =
                   Source.settle(Broken, :session, [{"a", :ack}, {"b", :ack}])
        end)

      assert log =~ "settle answered entries that are not"
      assert log =~ ":nonsense"
    end

    test "close is :ok whatever the source does" do
      put(:close, :raise)

      assert capture_log(fn -> assert Source.close(Broken, :session, :normal) == :ok end) =~
               "close broke"

      put(:close, :nope)

      assert capture_log(fn -> assert Source.close(Broken, :session, :normal) == :ok end) =~
               ":nope"
    end

    test "call_context sets the call's time" do
      assert Source.call_context(%{tenant_id: "t"}, 5_000) == %{
               tenant_id: "t",
               time_left_ms: 5_000
             }
    end
  end

  describe "MemorySource" do
    test "hides a received message for the hold and delivers it again after, counted" do
      {name, session} = queue()
      id = MemorySource.push(name, "x")

      assert {:ok, [%{id: ^id, receive_count: 1, handle: first}]} =
               MemorySource.receive(session, 10, 0, 30_000)

      assert MemorySource.receive(session, 10, 0, 30_000) == {:ok, []}
      MemorySource.advance(name, 30_000)

      assert {:ok, [%{id: ^id, receive_count: 2, handle: second}]} =
               MemorySource.receive(session, 10, 0, 30_000)

      assert first != second

      assert {:ok, [{^first, {:error, "stale", _}}]} =
               MemorySource.settle(session, [{first, :ack}])

      assert {:ok, [{^second, :ok}]} = MemorySource.settle(session, [{second, :ack}])
      assert MemorySource.pending(name) == []
      assert MemorySource.settled(name) == [{id, :ack}]
    end

    test "a retry comes back after its delay; a reject leaves the queue" do
      {name, session} = queue()
      retried = MemorySource.push(name, "a")
      rejected = MemorySource.push(name, "b")

      {:ok, [%{handle: a}, %{handle: b}]} = MemorySource.receive(session, 10, 0, 30_000)

      assert {:ok, [{^a, :ok}, {^b, :ok}]} =
               MemorySource.settle(session, [{a, {:retry, 1_000}}, {b, :reject}])

      assert MemorySource.receive(session, 10, 0, 30_000) == {:ok, []}
      MemorySource.advance(name, 1_000)

      assert {:ok, [%{id: ^retried, receive_count: 2}]} =
               MemorySource.receive(session, 10, 0, 30_000)

      assert MemorySource.rejected(name) == [rejected]
    end

    test "a receive takes at most max, and waits for a message pushed meanwhile" do
      {name, session} = queue()
      for n <- 1..3, do: MemorySource.push(name, "#{n}")
      assert {:ok, [_, _]} = MemorySource.receive(session, 2, 0, 30_000)

      {other, other_session} = queue()
      task = Task.async(fn -> MemorySource.receive(other_session, 1, 1_000, 30_000) end)
      MemorySource.push(other, "late")
      assert {:ok, [%{body: "late"}]} = Task.await(task)
    end

    test "fail_next fails the next call once" do
      {name, session} = queue()
      MemorySource.fail_next(name, :receive, "timeout", "slow")
      assert MemorySource.receive(session, 1, 0, 1_000) == {:error, "timeout", "slow"}
      assert MemorySource.receive(session, 1, 0, 1_000) == {:ok, []}
      assert {:error, "not_found", _} = MemorySource.open(%{queue: "no-such-queue"}, %{})
    end
  end
end
