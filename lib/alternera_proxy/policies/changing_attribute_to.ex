defmodule AlterneraProxy.Policies.ChangingAttributeTo do
  @moduledoc """
  Ash policy check that is true when a create/update changeset sets
  `attribute` to one of `values`, and that value is not already the
  record's. For an attribute whose values are gated by different licences
  (a pipeline store's `kind`: `:synchronized` and `:persistent`), where
  `AlterneraProxy.Policies.ChangingAnyAttribute` can only say "away from
  the default".

      policy [action_type([:create, :update]),
              {AlterneraProxy.Policies.ChangingAttributeTo,
               attribute: :kind, values: [:persistent]}] do
        forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :persistent_store}
        authorize_if always()
      end

  A value given as an expression (an atomic update) cannot be compared,
  so the check is true and the gate applies. On other contexts it is
  false.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(opts) do
    "setting #{inspect(Keyword.fetch!(opts, :attribute))} to one of " <>
      inspect(Keyword.fetch!(opts, :values))
  end

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, %{changeset: %Ash.Changeset{} = changeset}, opts) do
    attr = Keyword.fetch!(opts, :attribute)
    values = Keyword.fetch!(opts, :values)

    case new_value(changeset, attr) do
      :not_changing -> false
      :unknown -> true
      {:ok, value} -> value in values and not already?(changeset, attr, value)
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp already?(%Ash.Changeset{action_type: :update, data: data}, attr, value),
    do: Map.get(data, attr) == value

  defp already?(_changeset, _attr, _value), do: false

  # As `ChangingAnyAttribute`: on an atomic update the value is in the
  # changeset's atomics, not its attributes.
  defp new_value(changeset, attr) do
    with :error <- Map.fetch(changeset.attributes, attr),
         :error <- fetch_atomic(changeset.atomics, attr),
         :error <- fetch_atomic(changeset.create_atomics, attr) do
      :not_changing
    else
      {:ok, value} -> {:ok, value}
      :unknown -> :unknown
    end
  end

  defp fetch_atomic(atomics, attr) do
    case Keyword.fetch(atomics, attr) do
      {:ok, value} -> if Ash.Expr.expr?(value), do: :unknown, else: {:ok, value}
      :error -> :error
    end
  end
end
