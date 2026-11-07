defmodule AlterneraProxy.HoldTestPlugin do
  @moduledoc """
  A step plugin for the tests of `Plugin.Provisional.Hold`: in Before it
  holds a term that names the exchange's owner, and `release/3` tells that
  process what it got back. It is not installed; a test prepares a Throttle
  step and puts this module in its place (`Pipelines.GuardsTest`). The
  step's id picks the behaviour: `"plain"` holds with no summary of its
  own, `"summed"` adds one to the hold and to the release, and `"raising"`
  raises in `release/3`. It opens the rest of the exchange
  (`exchange_opener/0`) without a rank.
  """

  use AlterneraProxy.Plugin,
    id: "hold_test",
    name: "Hold test",
    description: "Holds a term for the rest of the exchange, for the SDK's tests.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Hold

  alias AlterneraProxy.Plugin.Provisional.Hold

  @impl true
  def init(settings), do: {:ok, settings || %{}}

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  @impl true
  def request(_request, _opts, %{step: "summed"} = context),
    do: {:hold, held(context), %{held: "one"}}

  def request(_request, _opts, context), do: {:hold, held(context)}

  defp held(context), do: %{notify: Hold.owner(context), step: context.step}

  @impl AlterneraProxy.Plugin.Provisional.Hold
  def release(%{notify: pid, step: step}, outcome, context) do
    send(pid, {:released, step, outcome, context})

    case step do
      "raising" -> raise "the release broke"
      "summed" -> {:ok, %{release: "done"}}
      _plain -> :ok
    end
  end

  # An opener without a rank: it is not ordered among the others.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def exchange_opener,
    do: %{
      close_does: "gives the test term back",
      refusal_status: nil,
      holds: "Holds a test term until its Close in After."
    }

  @impl true
  def editor, do: {:builtin, :exchange_guard}

  @impl true
  def describe(_settings), do: "Holds a term for the tests"

  @impl true
  def raises(_settings), do: []
end
