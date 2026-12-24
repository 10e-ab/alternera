defmodule Alternera.Specs.Changes.ResolveTarget do
  @moduledoc """
  Looks a new link's target up within the tenant before it is written and
  keeps its name in `target_name`; refuses a target the tenant does not
  have (`Specs.Targets`), so a spec never points at another tenant's
  system, pipeline or API definition.
  """

  use Ash.Resource.Change

  alias Alternera.Specs.Targets

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      kind = Ash.Changeset.get_attribute(changeset, :kind)
      id = Ash.Changeset.get_attribute(changeset, :target_id)

      case Targets.names(changeset.tenant, kind, [id]) do
        {:ok, %{^id => name}} ->
          Ash.Changeset.force_change_attribute(changeset, :target_name, name)

        {:ok, _none} ->
          Ash.Changeset.add_error(changeset,
            field: :target_id,
            message: "is not a #{Targets.word(kind)} of the tenant"
          )

        # Logged by `Targets.names/3`.
        {:error, _error} ->
          Ash.Changeset.add_error(changeset, field: :target_id, message: "could not be read")
      end
    end)
  end
end
