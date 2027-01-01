defmodule Alternera.Proxy.ConnectionReaperTest do
  @moduledoc """
  Verifies the reaper that took over handler monitoring from the AcceptWorkers,
  so `:DOWN` cleanup no longer backs up behind a blocking `:gen_tcp.accept/2`.
  """
  use ExUnit.Case, async: false

  alias Alternera.Proxy.ConnectionReaper
  alias Alternera.Proxy.ConnectionTracker

  setup do
    ConnectionTracker.init_table()
    :ok
  end

  test "cleans up the ConnectionTracker row when a watched handler dies" do
    conn_id = :erlang.unique_integer([:positive])
    handler = spawn(fn -> Process.sleep(:infinity) end)

    ConnectionTracker.register(conn_id, handler)
    assert match?({:ok, _}, ConnectionTracker.get_info(conn_id))

    ConnectionReaper.watch(handler, conn_id)
    Process.exit(handler, :kill)

    wait_until(fn -> ConnectionTracker.get_info(conn_id) == :not_found end)
  end

  test "watching an already-dead handler still triggers cleanup" do
    conn_id = :erlang.unique_integer([:positive])
    handler = spawn(fn -> :ok end)
    # Ensure it is dead before we register/watch.
    wait_until(fn -> not Process.alive?(handler) end)

    ConnectionTracker.register(conn_id, handler)
    ConnectionReaper.watch(handler, conn_id)

    wait_until(fn -> ConnectionTracker.get_info(conn_id) == :not_found end)
  end

  test "removes the dead connection's tags and leaves other connections alone" do
    [dead, open] = for _ <- 1..2, do: :erlang.unique_integer([:positive])
    handlers = for _ <- 1..2, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(handlers, &Process.exit(&1, :kill)) end)

    for {conn_id, handler} <- Enum.zip([dead, open], handlers) do
      ConnectionTracker.register(conn_id, handler)
      ConnectionTracker.set_tenant(conn_id, "tenant")
      ConnectionTracker.set_site(conn_id, "site")
      ConnectionTracker.set_client(conn_id, "client")
      ConnectionReaper.watch(handler, conn_id)
    end

    assert tags(dead) == ["tenant", "site", "client"]

    Process.exit(hd(handlers), :kill)
    wait_until(fn -> ConnectionTracker.get_info(dead) == :not_found end)

    assert tags(dead) == [nil, nil, nil]
    assert {:ok, _} = ConnectionTracker.get_info(open)
    assert tags(open) == ["tenant", "site", "client"]
  end

  defp tags(conn_id) do
    client =
      case :ets.lookup(:proxy_connection_clients, conn_id) do
        [{^conn_id, _pid, client_id}] -> client_id
        [] -> nil
      end

    [ConnectionTracker.tenant_of(conn_id), ConnectionTracker.site_of(conn_id), client]
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        wait_until(fun, attempts - 1)
    end
  end
end
