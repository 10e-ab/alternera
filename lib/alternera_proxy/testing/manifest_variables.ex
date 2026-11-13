defmodule AlterneraProxy.Testing.ManifestVariables do
  @moduledoc """
  Writes the tenant variables a release or an import needs
  (`Pipelines.VariableManifest.writes/2`), as the person filling the forms:
  the variable's own policies decide (a tenant admin or test admin, the
  `:variables` licence).

    * `{:create, name, kind, value}` — a global variable, secret when
      `kind` is `:secret`;
    * `{:update, name, value}` — a new value for the plain global one;
    * `{:retype, name, kind, value}` — the global one made `kind` with
      `value`: a kind mismatch counts as missing, and filling it in changes
      the declaration every other use of the name relies on.

  Each write stands alone: one refused leaves the others done.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Testing.Variable

  @type write ::
          {:create, String.t(), :plain | :secret, String.t()}
          | {:update, String.t(), String.t()}
          | {:retype, String.t(), :plain | :secret, String.t()}

  @type result :: %{
          created: [String.t()],
          updated: [String.t()],
          failed: [%{name: String.t(), message: String.t()}]
        }

  @doc "Applies `writes` in `tenant_id` as `actor`."
  @spec apply(String.t(), term(), [write()]) :: result()
  def apply(tenant_id, actor, writes) do
    Enum.reduce(writes, %{created: [], updated: [], failed: []}, fn write, acc ->
      case write_one(tenant_id, actor, write) do
        {:ok, :created, name} ->
          %{acc | created: acc.created ++ [name]}

        {:ok, :updated, name} ->
          %{acc | updated: acc.updated ++ [name]}

        {:error, name, message} ->
          %{acc | failed: acc.failed ++ [%{name: name, message: message}]}
      end
    end)
  end

  defp write_one(tenant_id, actor, {:create, name, kind, value}) do
    attrs = %{
      tenant_id: tenant_id,
      key: name,
      value: value,
      is_secret: kind == :secret,
      is_global: true
    }

    case Ash.create(Variable, attrs, actor: actor, tenant: tenant_id) do
      {:ok, _variable} ->
        {:ok, :created, name}

      {:error, error} ->
        Logger.error(
          "Could not create tenant variable #{name} in #{tenant_id}: #{inspect(error)}"
        )

        {:error, name, message(error)}
    end
  end

  defp write_one(tenant_id, actor, {:update, name, value}),
    do: update(tenant_id, actor, name, %{value: value})

  defp write_one(tenant_id, actor, {:retype, name, kind, value}),
    do: update(tenant_id, actor, name, %{value: value, is_secret: kind == :secret})

  defp update(tenant_id, actor, name, attrs) do
    with {:ok, variable} <- global(tenant_id, actor, name),
         {:ok, _updated} <- Ash.update(variable, attrs, actor: actor, tenant: tenant_id) do
      {:ok, :updated, name}
    else
      {:error, error} ->
        Logger.error(
          "Could not update tenant variable #{name} in #{tenant_id}: #{inspect(error)}"
        )

        {:error, name, message(error)}
    end
  end

  defp global(tenant_id, actor, name) do
    Variable
    |> Ash.Query.filter(key == ^name and is_global == true)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  defp message(:not_found), do: "it is not defined here any more"
  defp message(%{errors: [_ | _] = errors}), do: Enum.map_join(errors, "; ", &Exception.message/1)
  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)
end
