defmodule AlterneraProxy.Pipelines.Calculations.Callers do
  @moduledoc """
  The `callers` of a pipeline (`Pipelines.Callers.callers_of/1`): the
  tenant's other pipelines that call it, as `%{id, name}` sorted by name.
  Asked for by field (`fields[pipeline]=…,callers` over the JSON:API), never
  loaded by default: it reads the tenant's pipelines once per record.

  When the pipelines cannot be read the value is nil (the error is logged
  by `callers_of/1`), so "unknown" is never shown as "nobody".
  """
  use Ash.Resource.Calculation

  alias AlterneraProxy.Pipelines.Callers

  @impl true
  def load(_query, _opts, _context), do: [:id, :tenant_id, :name]

  @impl true
  def calculate(records, _opts, _context) do
    Enum.map(records, fn record ->
      case Callers.callers_of(record) do
        {:ok, callers} -> callers
        {:error, _error} -> nil
      end
    end)
  end
end
