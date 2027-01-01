defmodule Alternera.StepWait.TimeoutError do
  @moduledoc "A step's time was up while it waited (`Alternera.StepWait`)."

  defexception [:time_left_ms]

  @impl true
  def message(%{time_left_ms: ms}), do: "the step was stopped after #{ms} ms"
end
