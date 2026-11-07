defmodule AlterneraProxyWeb.Assistant.DataAccess do
  @moduledoc """
  What the assistant may read of a tenant's recorded traffic
  (`Accounts.Tenant.assistant_data_access`) as the settings forms show and
  save it: the tenant's Assistant card (`TenantShow.AssistantSection`, on
  the tenant page's Assistant tab), and
  in the Free edition the installation's (`Admin.AssistantCard`), which is
  then the one Assistant card.

  Saved through the tenant's `:update_masking`, which checks the actor's
  role and refuses the change to a conversation key
  (`Validations.NotByAssistant`).
  """

  require Logger

  # {form value, attribute value, label}
  @levels [
    {"config_only", :config_only, "Configuration only"},
    {"masked", :masked, "Traffic, masked"},
    {"unmasked", :unmasked, "Traffic, unmasked"}
  ]

  @doc "The select's options, `{label, value}`."
  @spec options() :: [{String.t(), String.t()}]
  def options, do: Enum.map(@levels, fn {value, _level, label} -> {label, value} end)

  @doc "The form value of a stored level."
  @spec value(atom() | nil) :: String.t()
  def value(level), do: to_string(level || :config_only)

  @doc "The stored level of a form value, or nil for anything else."
  @spec level(term()) :: atom() | nil
  def level(value) do
    Enum.find_value(@levels, fn
      {^value, level, _label} -> level
      _ -> nil
    end)
  end

  @doc "The label of a stored level."
  @spec label(atom() | nil) :: String.t()
  def label(level) do
    Enum.find_value(@levels, "Configuration only", fn
      {_value, ^level, label} -> label
      _ -> nil
    end)
  end

  @doc """
  Saves the form `value` on `tenant`, acting as `actor`, when it is a level
  and differs from the stored one. `{:ok, tenant}` (unchanged when there was
  nothing to save) or `{:error, error}`, logged.
  """
  @spec save(struct(), term(), struct()) :: {:ok, struct()} | {:error, term()}
  def save(tenant, value, actor) do
    case level(value) do
      level when level in [nil, tenant.assistant_data_access] ->
        {:ok, tenant}

      level ->
        case Ash.update(tenant, %{assistant_data_access: level},
               action: :update_masking,
               actor: actor
             ) do
          {:ok, tenant} ->
            Logger.info(
              "[Assistant] data access of tenant #{tenant.id} set to #{level} by #{actor.id}"
            )

            {:ok, tenant}

          {:error, error} = result ->
            Logger.error(
              "[Assistant] data access of tenant #{tenant.id} not saved for #{actor.id}: #{inspect(error)}"
            )

            result
        end
    end
  end
end
