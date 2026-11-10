defmodule AlterneraProxy.Plugin.HoldingContainerTest do
  @moduledoc """
  Holding plugins (`Plugin.CallAdapter`) in their container form: the
  Throttle and Circuit breaker steps' own `call/3` and `leave/3`, entered
  per outbound call as a container's wrapper (`CallAdapter.enter_all/2`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.CircuitBreaker
  alias AlterneraProxy.Plugins.Throttle

  defp wrapper(settings), do: wrapper(Throttle, settings)

  defp wrapper(module, settings) do
    {:ok, opts} =
      module.init(Map.put(settings, "name", "#{module}-#{System.unique_integer([:positive])}"))

    {module, opts}
  end

  defp context, do: %{tenant_id: "around-#{System.unique_integer([:positive])}", time_left_ms: 50}

  test "a call enters, a second waits out its time and is refused, and a leave frees the turn" do
    name = "one-#{System.unique_integer([:positive])}"
    w = wrapper(%{"name" => name, "max_concurrent" => 1, "max_wait_ms" => 20})
    ctx = context()

    assert {:ok, [{Throttle, [_pass]}] = entered} = CallAdapter.enter_all([w], ctx)
    assert {:error, "throttled", _message, _retry} = CallAdapter.enter_all([w], ctx)
    :ok = CallAdapter.leave_all(entered, {:response, 200, []}, ctx)
    assert {:ok, entered} = CallAdapter.enter_all([w], ctx)
    CallAdapter.leave_all(entered, :not_sent, ctx)
  end

  test "a refusal inside gives back the turns entered before it, as a stack unwinds" do
    outer =
      wrapper(%{"name" => "outer-#{System.unique_integer([:positive])}", "max_concurrent" => 1})

    inner =
      wrapper(%{
        "name" => "inner-#{System.unique_integer([:positive])}",
        "max_concurrent" => 1,
        "max_wait_ms" => 0
      })

    ctx = context()
    {:ok, holding_inner} = CallAdapter.enter_all([inner], ctx)

    assert {:error, "throttled", _message, _retry} = CallAdapter.enter_all([outer, inner], ctx)
    # The outer turn went back: it can be taken again at once.
    assert {:ok, holding_outer} = CallAdapter.enter_all([outer], %{ctx | time_left_ms: 0})

    CallAdapter.leave_all(holding_outer ++ holding_inner, :not_sent, ctx)
  end

  test "a breaker is entered before a throttle, whatever the order: an open circuit takes no turn" do
    ctx = context()
    open = wrapper(CircuitBreaker, %{"failures" => 1, "open_ms" => 10_000})
    {:ok, entered} = CallAdapter.enter_all([open], ctx)
    CallAdapter.leave_all(entered, {:response, 500, []}, ctx)
    turn = wrapper(Throttle, %{"max_concurrent" => 1})

    assert {:error, "circuit_open", _message, %{status: 503, retry_after_ms: retry}} =
             CallAdapter.enter_all([turn, open], %{ctx | time_left_ms: 1_000})

    assert retry in 1..10_000
    # The throttle's only turn was never taken.
    assert {:ok, entered} = CallAdapter.enter_all([turn], %{ctx | time_left_ms: 0})
    CallAdapter.leave_all(entered, {:response, 200, []}, ctx)
  end

  test "a refused throttle gives the breaker's pass back as not sent, which counts as no failure" do
    ctx = context()
    breaker = wrapper(CircuitBreaker, %{"failures" => 1})
    full = wrapper(Throttle, %{"max_concurrent" => 1, "max_wait_ms" => 20})
    {:ok, holding} = CallAdapter.enter_all([full], ctx)

    assert {:error, "throttled", _message, %{status: 429}} =
             CallAdapter.enter_all([breaker, full], ctx)

    assert {:ok, entered} = CallAdapter.enter_all([breaker], ctx)
    CallAdapter.leave_all(entered ++ holding, {:response, 200, []}, ctx)
  end
end
