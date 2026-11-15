defmodule AlterneraProxy.Accounts.Changes.DeriveTenantSlug do
  @moduledoc """
  On create, gives a tenant that was given no `slug` one derived from its
  name and not yet taken (`AlterneraProxy.Accounts.TenantSlug`). A slug
  given explicitly is kept as is; the attribute's format constraint and the
  `:unique_slug` identity check it.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias AlterneraProxy.Accounts.{Tenant, TenantSlug}

  @impl true
  def change(changeset, _opts, _context) do
    # In the create's transaction, not while the changeset is built: a form
    # that validates on every key does not query, and the unique index
    # catches the rare create that takes the same slug in the meantime.
    Ash.Changeset.before_action(changeset, fn changeset ->
      name = Ash.Changeset.get_attribute(changeset, :name)

      if is_nil(Ash.Changeset.get_attribute(changeset, :slug)) and is_binary(name) do
        Ash.Changeset.force_change_attribute(changeset, :slug, unique_slug(name))
      else
        changeset
      end
    end)
  end

  defp unique_slug(name), do: name |> TenantSlug.derive() |> TenantSlug.available(&taken?/1)

  defp taken?(slug) do
    Tenant
    |> Ash.Query.filter(slug == ^slug)
    |> Ash.exists?(authorize?: false)
  end
end
