defmodule AlterneraProxy.Pipelines.Constructs.Close do
  @moduledoc """
  Closes what a step in Before opened for the rest of the exchange: a
  Throttle gives its turn back, a Circuit breaker counts the status the
  Implementation answered, a Response cache keeps its fill
  (`Plugins.Throttle`, `Plugins.CircuitBreaker`, `Plugins.ResponseCache`).

      %{"id" => "erp-turn-close", "plugin" => "close", "settings" => %{"of" => "erp-turn"}}

  A construct (`Pipelines.Construct`): the runner gives back what step `of`
  holds when the walk reaches the Close in the response head
  (`Pipelines.Runner`'s `close/2` and `released/3`).

  It stands in After only, at its top level, one for each opening step,
  in the reverse order of their steps in Before (`Pipelines.FlowCheck`).
  The After steps above it run inside what it closes, the ones below it
  outside. A Close whose step did not run (on another branch, disabled)
  closes nothing. A step that refused with `on_refusal: skip_to_after`
  lands below its Close: the After steps there run on its 429 or 503.
  """

  use AlterneraProxy.Pipelines.Construct,
    id: "close",
    name: "Close",
    description:
      "Closes what a Throttle, Circuit breaker or Response cache step in Before opened: gives the turn back, counts the status, keeps the fill. After only, added with its step."

  @impl true
  def init(%{"of" => of} = settings) when is_binary(of) and of != "" and map_size(settings) == 1,
    do: {:ok, %{of: of}}

  def init(_settings), do: {:error, ["Close takes of, the id of the step in Before it closes"]}

  @impl true
  def phases, do: [:response]

  @impl true
  def requirements(_opts), do: [:response]

  @impl true
  def sides, do: [:response]

  @impl true
  def editor, do: {:builtin, :close}

  @impl true
  def describe(%{"of" => of}), do: "Close #{of}"
  def describe(_settings), do: "Close"

  # It fails with no type of its own: what is wrong with its settings the
  # save refuses, and what it cannot do when it runs it skips.
  @impl true
  def raises(_settings), do: []
end
