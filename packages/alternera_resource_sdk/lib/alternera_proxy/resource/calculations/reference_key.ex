defmodule AlterneraProxy.Resource.Calculations.ReferenceKey do
  @moduledoc """
  The lookup key of the record a `belongs_to` names (`EUR` for an exchange
  rate's `base_currency`), the calculation `<relationship>_<key>` that
  `Transformers.AddReferenceKeys` adds. An expression, so the database
  answers it in the same query and the API can filter and sort on it.
  """

  use Ash.Resource.Calculation

  import Ash.Expr, only: [expr: 1, ref: 2]

  @impl true
  def init(opts) do
    if is_atom(opts[:relationship]) and is_atom(opts[:key]),
      do: {:ok, opts},
      else: {:error, "needs a relationship and a key"}
  end

  @impl true
  def expression(opts, _context), do: expr(^ref([opts[:relationship]], opts[:key]))
end
