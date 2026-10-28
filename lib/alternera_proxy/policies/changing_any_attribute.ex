defmodule AlterneraProxy.Policies.ChangingAnyAttribute do
  @moduledoc """
  Ash policy check that is true when a create/update changeset is changing
  **any** of the given attributes.

  This exists because the built-in `changing_attributes/1` check uses AND
  semantics — `changing_attributes([:a, :b, :c])` is only true when *all* of
  `:a`, `:b`, and `:c` are changing. For field-level license gating we need OR
  semantics: forbid the change when *any one* of a set of licensed fields is
  being written.

  A change that sets an attribute to its declared default does **not** count.
  The attribute default is the free-tier default (every install starts there),
  and reverting to it must stay possible after a license lapse — otherwise a
  downgraded install would be locked into licensed settings (pinned versions,
  enabled rate limits, bridging restrictions) it can no longer change. See
  `AlterneraProxy.Licensing.sets_non_default?/3`.

  Usage as a policy condition:

      policy [action_type([:create, :update]),
              {AlterneraProxy.Policies.ChangingAnyAttribute,
               attributes: [:mock_version, :spy_version, :compiled_pipelines_version]}] do
        forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :compiled_proxy_users}
        authorize_if always()
      end

  On non-changeset contexts (e.g. reads) it returns false, so a policy using it
  as a condition simply does not apply.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(opts) do
    "changing any of #{inspect(Keyword.get(opts, :attributes, []))}"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, %{changeset: %Ash.Changeset{} = changeset}, opts) do
    opts
    |> Keyword.get(:attributes, [])
    |> Enum.any?(fn attr ->
      case new_value(changeset, attr) do
        :not_changing ->
          false

        :unknown ->
          # Can't statically compare (expression atomic) — gate applies.
          true

        {:ok, value} ->
          not noop_write?(changeset, attr, value) and
            AlterneraProxy.Licensing.sets_non_default?(changeset.resource, attr, value)
      end
    end)
  end

  def match?(_actor, _context, _opts), do: false

  # A cast that re-writes the record's CURRENT value is not a change. Ash
  # keeps same-value casts in changeset.attributes, so without this a form
  # that round-trips existing values (every section save does) would trip the
  # gate for a downgraded tenant whose licensed-era value differs from the
  # attribute default — locking them out of unrelated fields in the same
  # action. Update-only: on creates there is no meaningful current value.
  defp noop_write?(%Ash.Changeset{action_type: :update, data: data}, attr, value) do
    Map.get(data, attr) == value
  end

  defp noop_write?(_changeset, _attr, _value), do: false

  # The new value being written for `attr`, or :not_changing / :unknown.
  # On atomic updates (Ash 3 default) the value lives in changeset.atomics —
  # as the cast literal for plain params — not in changeset.attributes, where
  # `Ash.Changeset.get_attribute/2` would fall back to the OLD value.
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
