defmodule Alternera.Changes.Transaction do
  @moduledoc """
  Several Ash writes in one transaction, with what each announces sent after
  the commit. Inside a bare `Repo.transaction/1` Ash does not know when that
  is, and their notifications are lost.
  """

  @doc """
  Runs `fun` in one transaction of `resources`: `{:error, reason}` from it
  rolls back and is returned as it is (`Ash.transact/3` alone would make an
  Ash error of it), anything else is returned in `:ok`.
  """
  @spec run(module() | [module()], (-> term())) :: {:ok, term()} | {:error, term()}
  def run(resources, fun) do
    ref = make_ref()

    try do
      Ash.transact(resources, fn ->
        case fun.() do
          {:error, reason} -> throw({ref, reason})
          result -> result
        end
      end)
    catch
      {^ref, reason} -> {:error, reason}
    end
  end
end
