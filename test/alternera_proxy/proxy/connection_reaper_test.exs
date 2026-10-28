defmodule AlterneraProxy.Proxy.ConnectionReaperTest do
  @moduledoc """
  Verifies the reaper that took over handler monitoring from the AcceptWorkers,
  so `:DOWN` cleanup no longer backs up behind a blocking `:gen_tcp.accept/2`.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.ConnectionReaper
  alias AlterneraProxy.Proxy.ConnectionTracker

  setup do
    ConnectionTracker.init_table()
    :ok
  end

  test "cleans up the ConnectionTracker row when a watched handler dies" do
    conn_id = :erlang.unique_integer([:positive])
    handler = spawn(fn -> Process.sleep(:infinity) end)

    ConnectionTracker.register(conn_id, handler)
    assert match?({:ok, _}, ConnectionTracker.get_info(conn_id))

    ConnectionReaper.watch(handler)
    Process.exit(handler, :kill)

    wait_until(fn -> ConnectionTracker.get_info(conn_id) == :not_found end)
  end

  test "watching an already-dead handler still triggers cleanup" do
    conn_id = :erlang.unique_integer([:positive])
    handler = spawn(fn -> :ok end)
    # Ensure it is dead before we register/watch.
    wait_until(fn -> not Process.alive?(handler) end)

    ConnectionTracker.register(conn_id, handler)
    ConnectionReaper.watch(handler)

    wait_until(fn -> ConnectionTracker.get_info(conn_id) == :not_found end)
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
