defmodule ReactiveProxy.RoutingRules.Changes.ValidateOverrides do
  @moduledoc """
  Validates and canonicalises the configuration-override keys of a rule's
  `metadata` on every write, and gates them on the `:rule_overrides`
  licence feature.

  Runs on the create and update actions, so the rule editor, the JSON:API,
  the MCP tools and the importer all meet the same rule:

  * A value `Overrides.parse/1` cannot read is refused with an error naming
    the key, never stored to be silently ignored on the request path.
  * A readable value is stored in today's vocabulary (`Overrides.normalize_metadata/1`),
    so a rule written with the 2025-10 spellings is rewritten the next time
    it is saved.
  * Without the feature, a write may not *introduce or change* an override.
    Same shape as the tenant settings gates: only a move away from "use the
    tenant default" is gated, so a rule that already carries overrides can
    still be saved for other reasons and an override can always be removed
    after a licence lapse. Whatever is stored stays inert on the request
    path regardless (`Overrides.effective/1`).
  """
  use Ash.Resource.Change

  alias ReactiveProxy.RoutingRules.Overrides

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :metadata) do
      validate(changeset, Ash.Changeset.get_attribute(changeset, :metadata))
    else
      changeset
    end
  end

  defp validate(changeset, metadata) do
    case Overrides.normalize_metadata(metadata) do
      {:error, invalid} ->
        Ash.Changeset.add_error(changeset,
          field: :metadata,
          message:
            "Invalid configuration override: " <>
              Enum.map_join(invalid, ", ", &Overrides.describe_invalid/1)
        )

      {:ok, normalized} ->
        if unlicensed_change?(changeset, normalized) do
          Ash.Changeset.add_error(changeset,
            field: :metadata,
            message: "Configuration overrides require the #{Overrides.feature()} licence feature"
          )
        else
          Ash.Changeset.force_change_attribute(changeset, :metadata, normalized)
        end
    end
  end

  # Gated only when the override set actually moves away from what is
  # stored (nothing, on create).
  defp unlicensed_change?(changeset, normalized) do
    {new_overrides, []} = Overrides.parse(normalized)
    {stored_overrides, _invalid} = Overrides.parse(stored_metadata(changeset))

    new_overrides != %{} and new_overrides != stored_overrides and
      not Overrides.licensed?()
  end

  defp stored_metadata(%Ash.Changeset{action_type: :create}), do: %{}
  defp stored_metadata(%Ash.Changeset{data: %{metadata: metadata}}), do: metadata
  defp stored_metadata(_changeset), do: %{}
end
