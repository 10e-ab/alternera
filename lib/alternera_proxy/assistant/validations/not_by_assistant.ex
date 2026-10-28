defmodule AlterneraProxy.Assistant.Validations.NotByAssistant do
  @moduledoc """
  Refuses a change to any of `:fields` made with the assistant's
  conversation key (spec 057): the assistant may not widen what it is
  allowed to read. On `Accounts.Tenant` it guards the masking group —
  `assistant_data_access` and the mask and redaction lists — on every
  action that accepts them, which covers the MCP settings tool, the
  JSON:API and an import alike.

  A validation, not a policy: the tenant's policies begin with a
  super-admin bypass, and a super admin's assistant would pass it.
  `AlterneraProxy.Assistant.ToolScope` also keeps the settings tool from
  the key; this is the layer behind it.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Accounts.ApiKey

  @impl true
  def init(opts) do
    case Keyword.get(opts, :fields) do
      [_ | _] -> {:ok, opts}
      _ -> {:error, "NotByAssistant needs a non-empty :fields list"}
    end
  end

  @impl true
  def validate(changeset, opts, context) do
    with %{conversation_id: conversation_id} when is_binary(conversation_id) <-
           ApiKey.from_actor(context.actor),
         [_ | _] = changing <-
           Enum.filter(opts[:fields], &Ash.Changeset.changing_attribute?(changeset, &1)) do
      Logger.warning(
        "[Assistant] conversation #{conversation_id} refused: may not change #{inspect(changing)}"
      )

      {:error,
       field: hd(changing), message: "the assistant may not change what it is allowed to read"}
    else
      _ -> :ok
    end
  end
end
