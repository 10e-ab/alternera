defmodule ReactiveProxy.Seeds do
  @moduledoc """
  Idempotent bootstrap helpers used by `priv/repo/seeds.exs`.

  These live in `lib/` rather than inline in the seed script so they can be
  tested — the fresh-install path is otherwise only exercised on a real
  install, which is exactly where a regression is most expensive.
  """

  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant

  @default_tenant_name "Default Organization"

  @doc "Name of the tenant created on a fresh install."
  def default_tenant_name, do: @default_tenant_name

  @doc """
  Fetch the default tenant, creating it if this is a fresh install.

  Creation goes through the `:create` action rather than `Ash.Seed.seed!/2`
  so the tenant inherits the installation's configured `:default_settings`
  (masking headers, query params and body patterns). Seeding wrote straight
  to the data layer, bypassing the action, and additionally passed empty
  masking lists — so the primary tenant of every fresh install recorded
  authorization headers and passwords in the clear, while any tenant created
  later through the UI was masked correctly.

  Only `:name` is passed: every other field must fall through to its default
  so there is a single source of truth for what a new tenant looks like.
  """
  def default_tenant! do
    case find_default_tenant() do
      {:ok, %Tenant{} = tenant} ->
        tenant

      _ ->
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: @default_tenant_name})
        |> Ash.create!(authorize?: false)
    end
  end

  defp find_default_tenant do
    Tenant
    |> Ash.Query.filter(name: @default_tenant_name)
    |> Ash.read_one(authorize?: false)
  end
end
