defmodule AlterneraProxy.TenantVarFixtures do
  @moduledoc """
  Tenant variables (`AlterneraProxy.Testing.Variable`) for tests of what
  pipelines do with them: a global plain or secret variable, created as
  the system would, its cache entry invalidated by the resource itself.
  """

  alias AlterneraProxy.Testing.Variable

  @doc "A global variable `key` of `tenant_id`; `secret: true` stores it encrypted."
  @spec create_variable(String.t(), String.t(), String.t(), keyword()) :: Variable.t()
  def create_variable(tenant_id, key, value, opts \\ []) do
    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: key, value: value, is_global: true, is_secret: Keyword.get(opts, :secret, false)},
      tenant: tenant_id
    )
    |> Ash.create!(tenant: tenant_id, authorize?: false)
  end
end
