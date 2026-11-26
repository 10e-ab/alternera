defmodule AlterneraProxy.Plugins.Camel.InboxTest do
  @moduledoc """
  A pushing source's inbox (`Plugins.Camel.Inbox`) and the push session's
  calls (`Plugins.Camel.Source`, delivery `push`) against a stand-in Host:
  a bare process that answers the `subscribe` and `source` calls as
  `PluginHosts.Host` does and tells the test what it was asked. No JVM; the
  host's side of push is `test/alternera_proxy/plugin_hosts/camel_source_test.exs`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Camel.Inbox
  alias AlterneraProxy.Plugins.Camel.Source

  @sink "sink-1"

  setup do
    test = self()
    host = spawn_link(fn -> host_loop(test, &default_answer/1) end)
    %{host: host}
  end

  # The stand-in Host: `answer` turns a source call's request into its
  # reply, `{:values, map}`, `{:refused, type, message}` or `{:error, reason}`.
  defp host_loop(test, answer) do
    receive do
      {:"$gen_call", from, {:subscribe, sink, pid}} ->
        send(test, {:subscribed, sink, pid})
        GenServer.reply(from, :ok)
        host_loop(test, answer)

      {:"$gen_call", from, {:source, payload, _deadline}} ->
        request = payload |> IO.iodata_to_binary() |> JSON.decode!()
        send(test, {:source_call, request})
        GenServer.reply(from, reply(answer.(request)))
        host_loop(test, answer)

      {:"$gen_cast", {:unsubscribe, sink}} ->
        send(test, {:unsubscribed, sink})
        host_loop(test, answer)

      {:answer, answer} ->
        host_loop(test, answer)
    end
  end

  defp reply({:values, values}), do: {:ok, JSON.encode!(%{"ok" => true, "values" => values})}

  defp reply({:refused, type, message}),
    do: {:ok, JSON.encode!(%{"ok" => false, "error" => %{"type" => type, "message" => message}})}

  defp reply({:error, _reason} = error), do: error

  defp default_answer(%{"verb" => "extend", "holds" => holds}),
    do: {:values, %{"results" => Enum.map(holds, &%{"handle" => &1["handle"], "ok" => true})}}

  defp default_answer(%{"verb" => "settle", "verdicts" => verdicts}),
    do: {:values, %{"results" => Enum.map(verdicts, &%{"handle" => &1["handle"], "ok" => true})}}

  defp default_answer(_request), do: {:values, %{}}

  defp answer(host, fun), do: send(host, {:answer, fun})

  defp start_inbox(host, opts \\ []) do
    {:ok, inbox} = Inbox.start(host, "orders", @sink, :json, opts)
    assert_receive {:subscribed, @sink, ^inbox}
    inbox
  end

  defp push(inbox, handles) do
    messages = Enum.map(handles, &%{"id" => &1, "handle" => &1, "body" => "body of #{&1}"})
    send(inbox, {:plugin_host_messages, @sink, %{"sink" => @sink, "messages" => messages}})
  end

  defp handles({:ok, messages}), do: Enum.map(messages, & &1["handle"])

  describe "take" do
    test "brings what was pushed, up to max, and waits for the first", %{host: host} do
      inbox = start_inbox(host)
      push(inbox, ~w(a b c))
      assert handles(Inbox.take(inbox, 2, 0)) == ~w(a b)
      assert handles(Inbox.take(inbox, 2, 0)) == ~w(c)

      waiting = Task.async(fn -> Inbox.take(inbox, 5, 2_000) end)
      Process.sleep(50)
      push(inbox, ~w(d))
      assert handles(Task.await(waiting)) == ~w(d)
      assert Inbox.take(inbox, 5, 50) == {:ok, []}
    end

    test "keeps the messages when the waiting caller died", %{host: host} do
      inbox = start_inbox(host)
      caller = spawn(fn -> Inbox.take(inbox, 5, 10_000) end)
      Process.sleep(50)
      Process.exit(caller, :kill)
      push(inbox, ~w(a))
      assert handles(Inbox.take(inbox, 5, 0)) == ~w(a)
    end

    # The inbox was busy past the take's wait: what came meanwhile is not
    # handed to a caller that may have given up.
    test "keeps the messages when the take's wait is over before they are handed out",
         %{host: host} do
      inbox = start_inbox(host)
      waiting = Task.async(fn -> Inbox.take(inbox, 5, 100) end)
      Process.sleep(30)
      :sys.suspend(inbox)
      push(inbox, ~w(a))
      Process.sleep(150)
      :sys.resume(inbox)
      assert Task.await(waiting) == {:ok, []}
      assert handles(Inbox.take(inbox, 5, 0)) == ~w(a)
    end

    test "answers session_lost once the host ends the session", %{host: host} do
      inbox = start_inbox(host)
      waiting = Task.async(fn -> Inbox.take(inbox, 5, 5_000) end)
      Process.sleep(50)

      send(inbox, {:plugin_host_messages, @sink, %{"sink" => @sink, "closed" => "reload"}})
      assert {:error, "session_lost", why} = Task.await(waiting)
      assert why =~ "reload"
      assert {:error, "session_lost", _why} = Inbox.take(inbox, 5, 0)
    end

    test "drops what is pushed after the session was lost", %{host: host} do
      inbox = start_inbox(host)
      send(inbox, {:plugin_host_messages, @sink, %{"sink" => @sink, "closed" => "reload"}})
      push(inbox, ~w(a b))
      assert :queue.is_empty(:sys.get_state(inbox).queue)
    end
  end

  describe "beat" do
    test "extends what is queued, drops what lapsed, and holds nothing before the open answered",
         %{host: host} do
      inbox = start_inbox(host, beat_ms: 50)
      push(inbox, ~w(a b))
      refute_receive {:source_call, _}, 150

      answer(host, fn %{"verb" => "extend", "holds" => holds} ->
        {:values,
         %{
           "results" =>
             Enum.map(holds, fn
               %{"handle" => "a"} -> %{"handle" => "a", "error" => %{"type" => "gone"}}
               %{"handle" => handle} -> %{"handle" => handle, "ok" => true}
             end)
         }}
      end)

      Inbox.opened(inbox, "s1")
      assert_receive {:source_call, %{"verb" => "extend", "session" => "s1", "holds" => holds}}, 500
      assert Enum.map(holds, & &1["handle"]) == ~w(a b)
      Process.sleep(20)
      assert handles(Inbox.take(inbox, 5, 0)) == ~w(b)
    end

    test "loses the session when the host no longer knows it", %{host: host} do
      inbox = start_inbox(host, beat_ms: 50)
      answer(host, fn _request -> {:refused, "unknown_session", "no session s1"} end)
      Inbox.opened(inbox, "s1")
      assert_receive {:source_call, %{"verb" => "extend"}}, 500
      Process.sleep(20)
      assert {:error, "session_lost", "no session s1"} = Inbox.take(inbox, 1, 0)
    end
  end

  describe "idle" do
    test "an inbox nobody uses closes its session and stops", %{host: host} do
      inbox = start_inbox(host, beat_ms: 50, idle_ms: 200)
      Inbox.opened(inbox, "s1")
      ref = Process.monitor(inbox)
      assert_receive {:source_call, %{"verb" => "close", "session" => "s1"}}, 1_000
      assert_receive {:DOWN, ^ref, :process, ^inbox, :normal}, 1_000
      assert_receive {:unsubscribed, @sink}
    end

    test "settles and extends (touch) keep it open though nothing is taken", %{host: host} do
      inbox = start_inbox(host, beat_ms: 50, idle_ms: 200)
      Inbox.opened(inbox, "s1")
      for _ <- 1..8 do
        Process.sleep(60)
        Inbox.touch(inbox)
      end

      assert Process.alive?(inbox)
      refute_received {:source_call, %{"verb" => "close"}}
      Inbox.stop(inbox)
    end

    # Its opener crashed before the open answered or the inbox was
    # stopped: nothing to close, but it does not stay.
    test "an inbox whose open never answered stops all the same", %{host: host} do
      inbox = start_inbox(host, beat_ms: 50, idle_ms: 150)
      ref = Process.monitor(inbox)
      assert_receive {:DOWN, ^ref, :process, ^inbox, :normal}, 1_000
      refute_received {:source_call, _}
    end
  end

  describe "a push session's calls (Source)" do
    defp session(host, inbox),
      do: %{
        delivery: :push,
        host: "camel",
        source: "orders",
        id: "s1",
        member: %{pid: host},
        codec: :json,
        inbox: inbox
      }

    test "a member that is gone loses the session: every handle answers gone", %{host: host} do
      session = session(host, start_inbox(host))

      for reason <- [:host_down, :host_gone, :host_restarting, :host_starting, :host_unavailable] do
        answer(host, fn _request -> {:error, reason} end)
        assert {:ok, [{"h", {:error, "gone", _}}]} = Source.extend(session, [{"h", 1_000}])
      end
    end

    test "a busy member or a garbled answer leaves the session: the handles are not gone",
         %{host: host} do
      session = session(host, start_inbox(host))

      for reason <- [:busy, :invalid_reply, :timeout] do
        answer(host, fn _request -> {:error, reason} end)
        assert {:ok, [{"h", {:error, type, _}}]} = Source.extend(session, [{"h", 1_000}])
        refute type == "gone"
      end
    end

    test "a receive keeps a message whose extend failed but was not gone", %{host: host} do
      inbox = start_inbox(host)
      session = session(host, inbox)
      push(inbox, ~w(a b))

      answer(host, fn %{"verb" => "extend"} ->
        {:values,
         %{
           "results" => [
             %{"handle" => "a", "error" => %{"type" => "gone", "message" => "lapsed"}},
             %{"handle" => "b", "error" => %{"type" => "broker_failure", "message" => "busy"}}
           ]
         }}
      end)

      assert {:ok, [%{handle: "b"}]} = Source.receive(session, 5, 0, 30_000)
    end

    test "a settle or an extend counts as using the inbox", %{host: host} do
      inbox = start_inbox(host, beat_ms: 50, idle_ms: 200)
      Inbox.opened(inbox, "s1")
      session = session(host, inbox)

      for _ <- 1..6 do
        Process.sleep(60)
        Source.settle(session, [{"h", :ack}])
      end

      assert Process.alive?(inbox)
      Inbox.stop(inbox)
    end
  end
end
