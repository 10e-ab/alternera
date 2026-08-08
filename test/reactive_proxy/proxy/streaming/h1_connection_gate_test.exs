defmodule ReactiveProxy.Proxy.Streaming.H1ConnectionGateTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H1Connection

  # The gate reads its config per call, so per-test app-env overrides work.
  defp put_gate_env(max, wait_ms) do
    old_max = Application.get_env(:reactive_proxy, :tls_connect_gate_max_concurrent)
    old_wait = Application.get_env(:reactive_proxy, :tls_connect_gate_wait_ms)
    Application.put_env(:reactive_proxy, :tls_connect_gate_max_concurrent, max)
    Application.put_env(:reactive_proxy, :tls_connect_gate_wait_ms, wait_ms)

    on_exit(fn ->
      restore = fn
        key, nil -> Application.delete_env(:reactive_proxy, key)
        key, val -> Application.put_env(:reactive_proxy, key, val)
      end

      restore.(:tls_connect_gate_max_concurrent, old_max)
      restore.(:tls_connect_gate_wait_ms, old_wait)
    end)
  end

  test "bounds concurrent executions to the configured cap and completes all callers" do
    put_gate_env(8, 5_000)

    # observed[1] = current in-gate count, observed[2] = high-water mark
    observed = :atomics.new(2, signed: true)

    results =
      1..200
      |> Task.async_stream(
        fn _ ->
          H1Connection.with_tls_connect_gate(fn ->
            now = :atomics.add_get(observed, 1, 1)

            # ratchet the high-water mark
            prev = :atomics.get(observed, 2)
            if now > prev, do: :atomics.compare_exchange(observed, 2, prev, now)

            Process.sleep(10)
            :atomics.sub(observed, 1, 1)
            {:ok, :connected}
          end)
        end,
        max_concurrency: 100,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, res} -> res end)

    assert Enum.all?(results, &(&1 == {:ok, :connected}))
    high_water = :atomics.get(observed, 2)
    assert high_water <= 8, "gate admitted #{high_water} concurrent callers (cap 8)"
    # No lower-bound assertion on high_water: on a CPU-starved box the
    # tasks can serialize (high_water == 1), which is legal gate behavior —
    # asserting "some concurrency" was an intermittent full-suite flake.
  end

  test "sheds with :connect_gate_timeout when the cap stays saturated past the deadline" do
    put_gate_env(1, 100)

    holder =
      Task.async(fn ->
        H1Connection.with_tls_connect_gate(fn ->
          # Only has to outlast the shed call, which starts at t=50ms and
          # returns at t=150ms (the 100ms gate deadline above). 250ms keeps a
          # wide margin without the test paying for the rest of the hold.
          Process.sleep(250)
          {:ok, :held}
        end)
      end)

    # let the holder occupy the single slot
    Process.sleep(50)

    assert {:error, :connect_gate_timeout} =
             H1Connection.with_tls_connect_gate(fn -> {:ok, :never_runs} end)

    assert {:ok, :held} = Task.await(holder)
  end

  test "releases the slot when the connect fun raises" do
    put_gate_env(1, 200)

    assert_raise RuntimeError, fn ->
      H1Connection.with_tls_connect_gate(fn -> raise "boom" end)
    end

    # slot must be free again — this would shed if the raise leaked the claim
    assert {:ok, :after_crash} =
             H1Connection.with_tls_connect_gate(fn -> {:ok, :after_crash} end)
  end

  test "reclaims the slot of a holder killed brutally mid-dial" do
    put_gate_env(1, 1_000)

    # A holder blocked "in :ssl.connect" that gets Process.exit(:kill)
    # (exactly what H2HolderCodec does to bridge translators on inbound
    # RST_STREAM) — no unwinding, no `after`, the slot row stays behind.
    holder =
      spawn(fn ->
        H1Connection.with_tls_connect_gate(fn -> Process.sleep(60_000) end)
      end)

    Process.sleep(50)
    Process.exit(holder, :kill)
    Process.sleep(20)

    # A waiter finding the gate saturated must sweep the dead holder's row
    # and get the slot within its deadline — with the old :atomics counter
    # this leaked forever and every subsequent dial shed.
    assert {:ok, :reclaimed} =
             H1Connection.with_tls_connect_gate(fn -> {:ok, :reclaimed} end)
  end
end
