defmodule AlterneraProxy.Pipelines.Store.FillObserver do
  @moduledoc """
  A Response cache step's fill as a body observer (`Plugin.BodyObserver`):
  what `Plugin.Provisional.ResponseCache.keep/3` hands the step at its
  Close, for the step's `leave/3` to observe the body with. The door opens
  it with the response's head, feeds it each piece of the body as the
  client is sent it, and ends it once (`Store.ResponseFill`'s observers):
  a clean end stores the response and completes the flight
  (`ResponseFill.finalize/1`), any other drops the copy and abandons the
  flight, so its waiters run uncached.

  The copy is a `Store.ResponseFill` of this one fill, in memory up to its
  spill threshold and in a file past it, dropped past the body limit. The
  fill carries the head the step's Close saw when a step above the Close
  changed it (`head`); otherwise the entry keeps the head the door opens
  it with, the upstream's, its header names in their own case.
  """

  @behaviour AlterneraProxy.Plugin.BodyObserver

  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Pipelines.Store.ResponseLookup

  require Logger

  @doc "An observer for `fill`, not yet opened."
  @spec new(map()) :: {module(), map()}
  def new(fill), do: {__MODULE__, %{fill: fill, copy: nil, headless?: false}}

  @impl true
  def open(head, %{fill: fill} = state),
    do: {:ok, %{state | copy: ResponseFill.open([fill], head)}}

  # A body with no head is not kept: said once, not once per piece.
  @impl true
  def chunk(_bytes, %{copy: nil, headless?: true} = state), do: {:ok, state}

  def chunk(_bytes, %{copy: nil} = state) do
    Logger.warning(
      "Pipeline response cache #{state.fill.cache_id}: a piece of the body came before " <>
        "its head; the response is not kept"
    )

    {:ok, %{state | headless?: true}}
  end

  def chunk(bytes, state), do: {:ok, %{state | copy: ResponseFill.feed(state.copy, bytes)}}

  @impl true
  def finish(_trailers, %{copy: nil, fill: fill}) do
    ResponseLookup.give_up(fill, true)
  end

  def finish(trailers, %{copy: copy, fill: fill}) do
    case copy |> ResponseFill.trailers(trailers) |> ResponseFill.finalize() do
      :ok ->
        :ok

      {:bypass, reason} ->
        Logger.debug(
          "Pipeline response cache #{fill.cache_id}: the response was not kept: #{reason}"
        )
    end
  end

  @impl true
  def abort(_reason, %{copy: nil, fill: fill}), do: ResponseLookup.give_up(fill, false)
  def abort(reason, %{copy: copy}), do: ResponseFill.discard(copy, reason)
end
