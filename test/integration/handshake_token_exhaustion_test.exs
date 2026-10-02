defmodule ReactiveProxy.Integration.HandshakeTokenExhaustionTest do
  @moduledoc """
  Handshake-token exhaustion: one source address opens `max_pending_handshakes`
  silent connections to the reverse TLS port, and each holds a
  `ConnectionAdmission` handshake token for the whole ClientHello wait. Before
  the fair-share reclaim, every other connection — from any address, at either
  front door — was then refused as overloaded for as long as the flood lasted.

  Now a single address still gets the whole pool (a load test from one host is
  never refused), but a second address arriving at a full pool takes tokens
  back from the biggest holder, up to its fair share.

  Runs against the `ConnectionAdmission` singleton (its `init/1` creates named
  ETS tables, so no private instance can be started); `async: false`. The pool
  is shrunk to 100 for the test: the real 1000 needs ~2000 descriptors
  (both ends of every socket), past CI's open-file limit (`:emfile`).
  """
  use ExUnit.Case, async: false

  import ReactiveProxy.ReverseProxyTestHelpers, only: [start_reverse_listeners!: 1]

  alias ReactiveProxy.Proxy.ConnectionAdmission

  @localhost {127, 0, 0, 1}
  @other_address "198.51.100.7"
  @pool 100

  @tag timeout: 120_000
  test "a second address reclaims its fair share from one address holding silent TLS connections" do
    admission = Process.whereis(ConnectionAdmission)
    %{max_pending_handshakes: original_pool} = ConnectionAdmission.stats()
    :sys.replace_state(admission, &%{&1 | max_pending_handshakes: @pool})

    on_exit(fn ->
      :sys.replace_state(admission, &%{&1 | max_pending_handshakes: original_pool})
    end)

    # Tokens other tests still hold would count as extra addresses and skew
    # the fair share; start from an empty pool.
    wait_until(fn -> ConnectionAdmission.stats().pending_handshakes == 0 end, 15_000)
    %{max_pending_handshakes: max_pending} = ConnectionAdmission.stats()
    max_per_ip = :persistent_term.get({ConnectionAdmission, :max_connections_per_ip})

    # The premise: the per-IP cap does not stop one address taking the whole pool.
    assert max_per_ip >= max_pending

    listeners = start_reverse_listeners!(license: false, accept_workers: 4)

    # One address alone gets every token: no refusal, nothing reclaimed.
    %{total_reclaimed: reclaimed_before} = ConnectionAdmission.stats()
    sockets = open_silent(listeners.tls_port, max_pending)
    on_exit(fn -> Enum.each(sockets, &:gen_tcp.close/1) end)

    wait_until(fn -> ConnectionAdmission.stats().pending_handshakes >= max_pending end, 15_000)
    assert ConnectionAdmission.stats().total_reclaimed == reclaimed_before

    # The flooding address cannot grow past a full pool: it is the biggest
    # holder, so there is nobody to reclaim from on its behalf.
    assert {:error, :overloaded} = ConnectionAdmission.request_admission("127.0.0.1")

    # Another address (standing in for a forward-door client, whose
    # AcceptWorker asks for a token first) is admitted by reclaiming tokens,
    # up to its fair share of half the pool, then refused.
    fair_share = div(max_pending, 2)

    tokens =
      Enum.reduce_while(1..(max_pending + 1), [], fn _, acc ->
        case ConnectionAdmission.request_admission(@other_address) do
          {:ok, token} -> {:cont, [token | acc]}
          {:error, :overloaded} -> {:halt, acc}
        end
      end)

    on_exit(fn -> Enum.each(tokens, &ConnectionAdmission.release_handshake/1) end)

    assert length(tokens) == fair_share
    assert ConnectionAdmission.stats().total_reclaimed - reclaimed_before == fair_share

    # Each reclaimed token's socket was closed by the proxy.
    wait_until(fn -> Enum.count(sockets, &closed?/1) >= fair_share end, 5_000)
  end

  # Opens `n` connections that never send a byte. Connects in small batches so
  # the 128-deep listen backlog does not drop SYNs.
  defp open_silent(port, n) do
    1..n
    |> Enum.chunk_every(50)
    |> Enum.flat_map(fn batch ->
      socks =
        Enum.map(batch, fn _ ->
          {:ok, s} = :gen_tcp.connect(@localhost, port, [:binary, active: false], 5_000)
          s
        end)

      Process.sleep(20)
      socks
    end)
  end

  defp closed?(socket), do: :gen_tcp.recv(socket, 0, 0) == {:error, :closed}

  defp wait_until(fun, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met; stats=#{inspect(ConnectionAdmission.stats())}")

      true ->
        Process.sleep(50)
        do_wait(fun, deadline)
    end
  end
end
