defmodule AlterneraProxy.SSL.MintQueueTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.MintQueue

  # Starts everything that may start now, returning `[{tenant, job}]` in
  # start order.
  defp start_all(queue, started \\ []) do
    case MintQueue.pop(queue) do
      {:ok, tenant, job, queue} -> start_all(queue, [{tenant, job} | started])
      :none -> {Enum.reverse(started), queue}
    end
  end

  test "an empty queue has nothing to start" do
    assert :none = MintQueue.pop(MintQueue.new(4))
  end

  test "a tenant runs one job at a time, in arrival order" do
    queue =
      MintQueue.new(4)
      |> MintQueue.push(:a, 1)
      |> MintQueue.push(:a, 2)
      |> MintQueue.push(:a, 3)

    assert {[{:a, 1}], queue} = start_all(queue)
    assert {[{:a, 2}], queue} = queue |> MintQueue.done(:a) |> start_all()
    assert {[{:a, 3}], queue} = queue |> MintQueue.done(:a) |> start_all()
    assert {[], _queue} = queue |> MintQueue.done(:a) |> start_all()
  end

  test "different tenants run at the same time, up to the limit" do
    queue =
      MintQueue.new(2)
      |> MintQueue.push(:a, 1)
      |> MintQueue.push(:b, 1)
      |> MintQueue.push(:c, 1)

    assert {[{:a, 1}, {:b, 1}], queue} = start_all(queue)
    assert {[{:c, 1}], _queue} = queue |> MintQueue.done(:a) |> start_all()
  end

  test "a tenant with a backlog does not hold up a tenant that arrives later" do
    queue = Enum.reduce(1..100, MintQueue.new(1), &MintQueue.push(&2, :busy, &1))

    assert {[{:busy, 1}], queue} = start_all(queue)

    queue = MintQueue.push(queue, :late, :first)

    # The slot is taken; when it frees, the late tenant is next, ahead of the
    # busy tenant's ninety-nine waiting jobs.
    assert {[], queue} = start_all(queue)
    assert {[{:late, :first}], queue} = queue |> MintQueue.done(:busy) |> start_all()
    assert {[{:busy, 2}], _queue} = queue |> MintQueue.done(:late) |> start_all()
  end

  test "tenants with backlogs alternate" do
    queue =
      MintQueue.new(1)
      |> MintQueue.push(:a, 1)
      |> MintQueue.push(:a, 2)
      |> MintQueue.push(:b, 1)
      |> MintQueue.push(:b, 2)

    {order, _queue} =
      Enum.reduce(1..4, {[], queue}, fn _, {order, queue} ->
        {:ok, tenant, job, queue} = MintQueue.pop(queue)
        {[{tenant, job} | order], MintQueue.done(queue, tenant)}
      end)

    assert Enum.reverse(order) == [{:a, 1}, {:b, 1}, {:a, 2}, {:b, 2}]
  end

  test "a job pushed for a running tenant waits for that tenant's job to end" do
    queue = MintQueue.new(4) |> MintQueue.push(:a, 1)
    {[{:a, 1}], queue} = start_all(queue)

    queue = MintQueue.push(queue, :a, 2)

    assert {[], queue} = start_all(queue)
    assert {[{:a, 2}], _queue} = queue |> MintQueue.done(:a) |> start_all()
  end

  test "the tenant-less path is a tenant of its own" do
    queue = MintQueue.new(4) |> MintQueue.push(nil, 1) |> MintQueue.push(:a, 1)

    assert {[{nil, 1}, {:a, 1}], _queue} = start_all(queue)
  end
end
