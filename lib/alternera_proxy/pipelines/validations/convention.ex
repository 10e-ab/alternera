defmodule AlterneraProxy.Pipelines.Validations.Convention do
  @moduledoc """
  Refuses a write whose `field` breaks one of the tenant's refusing
  conventions on `kind` (`Pipelines.Conventions`): a test's name
  (`Testing.Test`, `Testing.PipelineTest`), a variable's key
  (`Testing.Variable`). Checked on a create, and on an update that changes
  the field, so a record saved before the rule stays editable.

  A warning rule lets the write through; the tool or the editor that
  saved it reports the warning (`Conventions.check/3` after the save). A
  write in an import's context (`Changes.ValidateSections.import_context/0`)
  is not refused either: an import is not stopped by a convention.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Pipelines.Conventions

  @impl true
  def init(opts) do
    if is_atom(opts[:field]) and opts[:kind] in Conventions.kinds(),
      do: {:ok, opts},
      else: {:error, "Convention needs a :field and a :kind of Conventions.kinds/0"}
  end

  @impl true
  def validate(changeset, opts, _context) do
    field = opts[:field]

    with true <-
           changeset.action_type == :create or
             Ash.Changeset.changing_attribute?(changeset, field),
         false <- Map.get(changeset.context, :pipeline_import) == true,
         tenant_id when is_binary(tenant_id) <- tenant_id(changeset),
         value = Ash.Changeset.get_attribute(changeset, field),
         [{:refuse, message} | _] <- Conventions.check(opts[:kind], value, tenant_id) do
      Logger.warning("Convention refused #{inspect(field)} #{inspect(value)}: #{message}")
      {:error, field: field, message: message}
    else
      _ -> :ok
    end
  end

  # The record's tenant; on a create, the changeset's own tenant when the
  # attribute is not set yet (attribute multitenancy fills it later).
  defp tenant_id(changeset) do
    case Ash.Changeset.get_attribute(changeset, :tenant_id) do
      nil -> if is_binary(changeset.tenant), do: changeset.tenant
      tenant_id -> to_string(tenant_id)
    end
  end
end
