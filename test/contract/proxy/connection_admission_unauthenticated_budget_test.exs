defmodule AlterneraProxy.Proxy.ConnectionAdmissionUnauthenticatedBudgetTest do
  @moduledoc """
  Connections that have not authenticated may fill only part of the node
  (FWD-5 of `docs/PROXY_SECURITY_REVIEW.md`). Below the budget an address is
  held by nothing but the per-address limit. Once the budget is full, an
  address gets a new connection only while it holds less than its share of
  the budget, the budget divided by the addresses that hold unauthenticated
  connections, so a few addresses cannot keep everyone else out.
  """

  # async: false — the count of unauthenticated connections is node-wide, and
  # the setup empties it.
  #
  # `DataCase` for the sandbox owner alone: admission asks whether the address
  # is registered to a proxy user, which reads the database when the address
  # cache is cold. Without an owner of its own that read rode on the previous
  # test's shared connection and died with it ("owner exited").
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Proxy.ConnectionAdmission

  @budget 4

  setup do
    ConnectionAdmission.reset_unauthenticated_counts()
    on_exit(&ConnectionAdmission.reset_unauthenticated_counts/0)
    :ok
  end

  defp connection_pid do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # Addresses no proxy user is registered for.
  defp address(n), do: "198.51.100.#{n}"

  defp connect(address) do
    pid = connection_pid()

    case ConnectionAdmission.request_admission_for_ip(address, pid,
           unauthenticated_budget: @budget
         ) do
      :ok -> {:ok, pid}
      other -> other
    end
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(10) && wait_until(fun, attempts - 1)
      true -> flunk("condition never held")
    end
  end

  test "below the budget an address is not held back" do
    for _ <- 1..3, do: assert({:ok, _pid} = connect(address(1)))
    assert ConnectionAdmission.unauthenticated_connection_count() == 3
  end

  test "at the budget an address over its share is refused and one under it is admitted" do
    for _ <- 1..3, do: assert({:ok, _pid} = connect(address(1)))
    assert {:ok, _pid} = connect(address(2))

    # Two addresses share a budget of four: two each.
    assert {:error, :ip_limit_exceeded} = connect(address(1))
    assert {:ok, _pid} = connect(address(2))
  end

  test "an address that holds nothing yet is admitted while the budget is full" do
    for _ <- 1..4, do: assert({:ok, _pid} = connect(address(1)))

    assert {:error, :ip_limit_exceeded} = connect(address(1))
    assert {:ok, _pid} = connect(address(3))
  end

  test "a connection that authenticates leaves the count" do
    pids = for _ <- 1..4, do: elem(connect(address(1)), 1)
    assert {:error, :ip_limit_exceeded} = connect(address(1))

    Enum.each(Enum.take(pids, 3), &ConnectionAdmission.mark_authenticated/1)
    assert ConnectionAdmission.unauthenticated_connection_count() == 1

    assert {:ok, _pid} = connect(address(1))
  end

  test "a connection that ends leaves the count" do
    pids = for _ <- 1..4, do: elem(connect(address(1)), 1)
    assert {:error, :ip_limit_exceeded} = connect(address(1))

    Enum.each(pids, &Process.exit(&1, :kill))
    wait_until(fn -> ConnectionAdmission.unauthenticated_connection_count() == 0 end)

    assert {:ok, _pid} = connect(address(1))
  end

  test "a refused connection takes no per-address slot" do
    for _ <- 1..4, do: assert({:ok, _pid} = connect(address(4)))
    before = ConnectionAdmission.get_ip_connection_count(address(4))

    assert {:error, :ip_limit_exceeded} = connect(address(4))
    assert ConnectionAdmission.get_ip_connection_count(address(4)) == before
  end
end
