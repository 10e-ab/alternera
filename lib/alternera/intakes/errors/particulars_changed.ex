defmodule Alternera.Intakes.Errors.ParticularsChanged do
  @moduledoc """
  A request's Edit that was not saved, because someone else changed what
  it would write (`Intakes.Particulars`), so the whole of it is rolled
  back. `now` is what those particulars say now, which `Ash.transact/3`
  would otherwise turn into an unknown error.
  """
  use Splode.Error, fields: [:now], class: :invalid

  def message(%{now: now}),
    do: "changed since it was opened: #{Enum.map_join(now, ", ", &elem(&1, 0))}"
end
