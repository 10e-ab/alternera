defmodule Alternera.Accounts.Changes.ConvertRetention do
  @moduledoc """
  Ash change that keeps a tenant's retention numbers in step with its
  partition interval, on every write path.

  A retention is a bare number counted in `partition_interval`. A write that
  changes the interval alone would leave 4 weeks standing as 4 hours, and the
  next cleanup would drop almost everything. So a retention the write does not
  give is converted (`Partition.Period.convert_retention/3`, never to less
  than before), and the validations then refuse one past the new interval's
  bounds, naming the field to give. A retention the write does give is taken
  as counted in the new interval.

  Without `:advanced_retention` the interval in force is a week whatever is
  stored (`Tenant.effective_partition_interval/1`), so the numbers given are
  weeks:

    * one that says what the stored number comes to in weeks changes nothing,
      so a form saved as it was opened keeps 168 hours as 168 hours;
    * any other makes the stored interval a week as well, and the retentions
      not given are converted with it. Had the interval stayed, a 4 saved as
      weeks would be read as hours once the licence is back.

  Those conversions are written from `before_action`, after the policies and
  the validations: they are the tenant's own numbers in another unit, not
  licensed settings the caller changes, and one past the bounds for weeks is
  kept rather than cut.
  """

  use Ash.Resource.Change

  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing
  alias Alternera.Partition.Period

  @impl true
  def change(changeset, _opts, _context) do
    stored = changeset.data.partition_interval || :week
    interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week

    cond do
      interval != stored and Licensing.feature_enabled?(:advanced_retention) ->
        put(changeset, converted(changeset, stored, interval))

      interval != stored ->
        convert_on_write(changeset, stored, interval)

      stored == :week or Licensing.feature_enabled?(:advanced_retention) ->
        changeset

      true ->
        weeks_given(changeset, stored)
    end
  end

  @doc "Whether the write names the field, with the value it has or another."
  @spec given?(Ash.Changeset.t(), atom()) :: boolean()
  def given?(changeset, field) do
    Map.has_key?(changeset.params, field) or
      Map.has_key?(changeset.params, Atom.to_string(field))
  end

  @doc """
  Whether the write decides how long the field is kept: a new number, or the
  stored one given again as weeks where it counted something else.
  """
  @spec decides?(Ash.Changeset.t(), atom()) :: boolean()
  def decides?(changeset, field) do
    Ash.Changeset.changing_attribute?(changeset, field) or
      (Map.get(changeset.context, :retention_in_weeks, false) and given?(changeset, field))
  end

  defp weeks_given(changeset, stored) do
    given = Enum.filter(Tenant.retention_period_fields(), &given?(changeset, &1))

    case Enum.reject(given, &unchanged?(changeset, &1, stored)) do
      [] ->
        Enum.reduce(given, changeset, &Ash.Changeset.clear_change(&2, &1))

      _changed ->
        values = Map.new(given, &{&1, Ash.Changeset.get_attribute(changeset, &1)})

        changeset
        |> Ash.Changeset.set_context(%{retention_in_weeks: true})
        |> convert_on_write(stored, :week)
        |> Ash.Changeset.before_action(&put(&1, Map.put(values, :partition_interval, :week)))
    end
  end

  defp unchanged?(changeset, field, stored) do
    kept = Map.get(changeset.data, field)

    kept != nil and
      Ash.Changeset.get_attribute(changeset, field) ==
        Period.convert_retention(kept, stored, :week)
  end

  defp convert_on_write(changeset, from, to) do
    values = converted(changeset, from, to)
    Ash.Changeset.before_action(changeset, &put(&1, values))
  end

  defp converted(changeset, from, to) do
    for field <- Tenant.retention_period_fields(),
        not given?(changeset, field),
        value = Map.get(changeset.data, field),
        into: %{},
        do: {field, Period.convert_retention(value, from, to)}
  end

  defp put(changeset, values), do: Ash.Changeset.force_change_attributes(changeset, values)
end
