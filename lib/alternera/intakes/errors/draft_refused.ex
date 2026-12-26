defmodule Alternera.Intakes.Errors.DraftRefused do
  @moduledoc """
  A request's draft that was not put into its pipeline
  (`Intakes.DraftIntoPipeline`), so the whole of it is rolled back. It
  carries the `reason`, which `Ash.transact/3` would otherwise turn into an
  unknown error.
  """
  use Splode.Error, fields: [:reason], class: :invalid

  def message(%{reason: reason}),
    do: "the draft was not put into its pipeline: #{inspect(reason)}"
end
