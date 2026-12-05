defmodule Alternera.Plugins.RequestMemoryLimitsTest do
  @moduledoc """
  The Request plugin's JSON-path read of a source held in a file, at the
  proxy's memory limits: a body past 16 MiB, the step heap limit of the
  read's own processes, and the held-bytes budget, with no room at all and
  with no room for now.
  The rest of the plugin is in `Alternera.Plugins.RequestTest`.
  """

  # async: false — the tests lower process-wide limits that every running
  # step reads: the `:step_heap` config of `:alternera_plugin_sdk`, the
  # `HeldBytesBudget` limit and the `:proxy` claim wait.
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Runner.Result
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.ScopedEnv

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    # Tells the test what it was asked; only the 16 MiB read gets here.
    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})
      {:ok, %{status: 200, headers: [], body: "{}", exchange_id: "call-200"}}
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"

  @request %{
    id: "exchange-1",
    method: "GET",
    url: "http://h/orders",
    path: "/orders",
    headers: %{},
    pipeline_vars: %{"lang" => "sv"}
  }

  setup do
    ScopedEnv.put_test_override(:forward_call, StubCall)
    dir = Path.join(System.tmp_dir!(), "request_source_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp settings(overrides) do
    Map.merge(
      %{
        "method" => "POST",
        "url" => "https://api.example.com/v2/translate?lang=${var.lang}",
        "headers" => [%{"name" => "Accept", "value" => "application/json"}],
        "target" => %{"in" => "vars", "name" => "result"},
        "proxy_user_id" => @user
      },
      overrides
    )
  end

  defp pipeline(section, settings) do
    step = %{"plugin" => "request", "id" => "call-service", "settings" => settings}

    Map.merge(
      %{id: "p", name: "t", tenant_id: "tenant-1"},
      Runner.prepare(%{section => [step]}, %{tenant_id: "tenant-1"})
    )
  end

  defp held(dir, bytes) do
    path = Path.join(dir, "exchange-#{System.unique_integer([:positive])}-held-request")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  defp run_held(settings, body) do
    Runner.run_body(
      [pipeline(:on_receive, settings)],
      :request_body,
      body,
      nil,
      Runner.exchange(@request)
    )
  end

  describe "a source held in a file" do
    # No 16 MiB cap of its own: the limit, the claim and the reader's heap
    # limit bound it. Here rather than in the async `RequestTest`: the read
    # claims about 17 MiB of the node's held-bytes budget, which the async
    # tests beside it share, and a refused claim fails the step.
    test "a JSON path reads a body past 16 MiB when no limit stands in its way", %{dir: dir} do
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.id"}}
      pad = :binary.copy("p", 17 * 1024 * 1024)

      assert %Result{status: :cont} =
               run_held(settings(by_path), held(dir, ~s({"id":"o-2","pad":"#{pad}"})))

      assert_received {:called, %{body: "o-2"}}
    end

    # The read runs in processes of its own under the step heap limit
    # (`StepHeap.max_words/1`): the scan for the body's size, the decode
    # for the value's. One that passes it is killed and the step fails, the
    # proxy's own process untouched. The limit is lowered here, as no body
    # within the exchange's limit reaches the production floor.
    test "a JSON path read that passes its memory limit fails the step", %{dir: dir} do
      before = Application.get_env(:alternera_plugin_sdk, :step_heap)

      Application.put_env(:alternera_plugin_sdk, :step_heap,
        floor_words: 200_000,
        words_per_byte: 0
      )

      on_exit(fn ->
        if before,
          do: Application.put_env(:alternera_plugin_sdk, :step_heap, before),
          else: Application.delete_env(:alternera_plugin_sdk, :step_heap)
      end)

      Alternera.LogLevelHelpers.raise_module_level(Location, :warning)
      # 1.6 MB: room for the scan, whose 64 KiB file blocks count against
      # it, not for the array's 300,000 decoded elements.
      # An array of small numbers, so the decode builds a heap of terms; a
      # long string would be a sub-binary of the body and never trip it.
      pad = Enum.map_join(1..300_000, ",", fn _ -> "1" end)
      body = held(dir, ~s({"id":"o-1","pad":[) <> pad <> "]}")
      {:ok, location} = Location.parse(%{"in" => "request_body", "path" => "$.pad"})

      view =
        Location.empty_view()
        |> Map.put(:request_body, body)
        |> Map.put(:limits, %{body_bytes: %{request_body: 1_048_576}})

      # Read outside the runner: the runner limits the step's own process
      # with the same StepHeap and would stop the step first.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, message} = Location.read(location, view)
          assert message =~ "stopped at its memory limit"
        end)

      assert log =~ "passed its memory limit"

      # The id beside it is read through the index, the array never decoded.
      {:ok, by_id} = Location.parse(%{"in" => "request_body", "path" => "$.id"})
      assert Location.read(by_id, view) == {:ok, "o-1"}
    end

    # The claim is for the value the path picks, not for the body: 14 times
    # the 500 KB string here, past the whole 5 MiB, not its 5-byte neighbour.
    test "a JSON path read the proxy has no memory for fails the step", %{dir: dir} do
      before = HeldBytesBudget.set_limit(5 * 1_048_576)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.pad"}}
      body = held(dir, ~s({"id":"o-3","pad":"#{:binary.copy("p", 500_000)}"}))

      assert %Result{
               status: :error,
               error: %Error{type: "body_too_large", status: 413, message: message}
             } = run_held(settings(by_path), body)

      assert message =~ "the step would hold about 6.7 MiB"
      refute_received {:called, _}
    end

    test "a JSON path read the proxy has no room for now fails as its load, 503", %{dir: dir} do
      before = HeldBytesBudget.set_limit(20 * 1_048_576)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)
      # The read waits for room as long as the claim wait allows (10 s by
      # default, at most half the step's time): the holder below never
      # lets go while it waits, so 100 ms is wait enough.
      proxy = Application.get_env(:alternera, :proxy, [])

      Application.put_env(
        :alternera,
        :proxy,
        Keyword.put(proxy, :held_memory_claim_wait_ms, 100)
      )

      on_exit(fn -> Application.put_env(:alternera, :proxy, proxy) end)
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.pad"}}
      body = held(dir, ~s({"id":"o-4","pad":"#{:binary.copy("p", 500_000)}"}))

      # Another exchange holds most of the budget for longer than the read waits.
      test = self()

      holder =
        Task.async(fn ->
          {:ok, claim} = HeldBytesBudget.claim(15 * 1_048_576)
          send(test, :claimed)
          receive do: (:release -> HeldBytesBudget.release(claim))
        end)

      assert_receive :claimed

      try do
        assert %Result{
                 status: :error,
                 error: %Error{
                   type: "memory_limit",
                   status: 503,
                   retry_after_ms: retry,
                   message: message
                 }
               } = run_held(settings(by_path), body)

        assert is_integer(retry) and retry > 0
        assert message =~ "budget could not take"
        refute_received {:called, _}
      after
        send(holder.pid, :release)
        Task.await(holder)
      end
    end
  end
end
