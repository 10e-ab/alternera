defmodule AlterneraProxy.Assistant.Validations.Available do
  @moduledoc """
  Refuses to start a conversation the assistant cannot run: the
  installation's switch or its licensing gate is off
  (`AlterneraProxy.Assistant.Access.installation_on?/0`), or the backend the
  conversation would run on is not offered to the acting user in its
  tenant (`Access.usable/2`). The sidebar never offers the button then;
  this keeps a stale browser tab honest.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Assistant.Access
  alias AlterneraProxy.Assistant.Availability

  @impl true
  def validate(changeset, _opts, context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    backend = Ash.Changeset.get_attribute(changeset, :backend)

    cond do
      not Access.installation_on?() ->
        Logger.warning(
          "[Assistant] refused: licensed=#{Availability.licensed?()} switched off on the installation"
        )

        {:error, message: "the assistant is not available on this installation"}

      backend not in Access.usable(context.actor || %{}, tenant_id) ->
        Logger.warning(
          "[Assistant] refused: backend #{inspect(backend)} is not offered in tenant #{inspect(tenant_id)}"
        )

        {:error, message: "the assistant is not available in this tenant"}

      true ->
        :ok
    end
  end
end
