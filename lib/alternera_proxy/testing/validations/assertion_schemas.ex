defmodule AlterneraProxy.Testing.Validations.AssertionSchemas do
  @moduledoc """
  A `json_schema` assertion's registry names exist in the tenant
  (`Testing.AssertionSchemas.save_errors/3`): a test's `assertions`, a
  pipeline test's `expectations` (`field`). Only a name is checked, and
  only when `field` is being changed, so a stored test whose schema was
  deleted since still renames and disables; a schema written in keeps the
  leniency it has always had.
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.Testing.AssertionSchemas

  @impl true
  def init(opts) do
    case Keyword.fetch(opts, :field) do
      {:ok, field} when is_atom(field) -> {:ok, opts}
      _missing -> {:error, "field is required"}
    end
  end

  @impl true
  def validate(changeset, opts, _context) do
    field = Keyword.fetch!(opts, :field)

    with true <- Ash.Changeset.changing_attribute?(changeset, field),
         tree when not is_nil(tree) <- Ash.Changeset.get_attribute(changeset, field),
         [message | _rest] <- AssertionSchemas.save_errors(tree, tenant_id(changeset)) do
      {:error, field: field, message: message}
    else
      _fits -> :ok
    end
  end

  defp tenant_id(changeset),
    do: Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant
end
