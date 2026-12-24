defmodule Alternera.Specs.Validations.HeadingOfSpec do
  @moduledoc """
  Refuses a scenario whose `heading` is not one of its spec's headings, or
  whose spec is not a spec of the tenant. The spec is read within the
  changeset's tenant, so a scenario cannot be put under another tenant's
  spec.
  """

  use Ash.Resource.Validation

  require Logger

  alias Alternera.Specs.Spec

  @impl true
  def validate(changeset, _opts, _context) do
    spec_id = Ash.Changeset.get_attribute(changeset, :spec_id)
    heading = Ash.Changeset.get_attribute(changeset, :heading)

    if is_nil(spec_id) or is_nil(heading),
      do: :ok,
      else: check(spec_id, heading, changeset.tenant)
  end

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "the heading is checked against the spec's headings"}

  defp check(spec_id, heading, tenant) do
    case Ash.get(Spec, spec_id, tenant: tenant, authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        {:error, field: :spec_id, message: "is not a spec of the tenant"}

      {:ok, spec} ->
        if heading in spec.headings,
          do: :ok,
          else: {:error, field: :heading, message: "is not one of the spec's headings"}

      {:error, error} ->
        Logger.error("Specs: failed to read spec #{spec_id} in #{tenant}: #{inspect(error)}")
        {:error, field: :spec_id, message: "could not be read"}
    end
  end
end
