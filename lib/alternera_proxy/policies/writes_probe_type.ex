defmodule AlterneraProxy.Policies.WritesProbeType do
  @moduledoc """
  Ash policy condition, true when a `AlterneraProxy.Testing.Test` create or
  update would produce a `:probe` test: the `type` attribute is being set to
  `:probe`, or the action's `type` argument (`:create_from_exchange`) is
  `:probe`.

  An update that leaves an existing probe's type alone does not match, so
  disabling or deleting a probe left over from before the flag was turned off
  stays possible.

  On non-changeset contexts (reads) it returns false, so a policy using it as
  a condition does not apply.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts), do: "writes a test of type :probe"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    probe_argument?(changeset) or probe_attribute?(changeset)
  end

  def match?(_actor, _context, _opts), do: false

  defp probe_argument?(changeset) do
    probe?(Ash.Changeset.get_argument(changeset, :type))
  end

  defp probe_attribute?(%Ash.Changeset{action_type: :create} = changeset) do
    probe?(Ash.Changeset.get_attribute(changeset, :type))
  end

  defp probe_attribute?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :type) and
      probe?(Ash.Changeset.get_attribute(changeset, :type)) and
      not probe?(Map.get(changeset.data, :type))
  end

  defp probe?(value), do: value in [:probe, "probe"]
end
