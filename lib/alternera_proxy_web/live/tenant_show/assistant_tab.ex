defmodule AlterneraProxyWeb.TenantShow.AssistantTab do
  @moduledoc """
  The tenant page's **Assistant** tab: a sub-tab bar over the assistant's
  parts that belong to this tenant.

    * **Settings**: the tenant's Assistant card
      (`AlterneraProxyWeb.TenantShow.AssistantSection`), its switch, who may
      use it, its backends and what it may read.
    * **Conventions**: the tenant's rules for names and descriptions
      (`AlterneraProxyWeb.TenantShow.ConventionsSection`).
    * **Context**: what the assistant gives a model to read in this tenant,
      part by part with its size, and the tenant's notes for the assistant
      (`AlterneraProxyWeb.TenantShow.ContextSection`).
    * **Recipes**: the tenant's own pipeline recipes, their editor, a
      search as a model runs it and their history
      (`AlterneraProxyWeb.TenantShow.RecipesSection`). `recipe_from`, from
      the page's `recipe_from` parameter, opens its editor filled from a
      pipeline.

  `AlterneraProxyWeb.TenantShowLive` shows the tab while the installation
  is licensed for the assistant (`Assistant.Availability.licensed?/0`) and
  passes the sub-tab as `active`, read from the URL's `assistant_tab`
  parameter, so a link opens a sub-tab. The sub-tab bar's clicks go to the
  page (`switch_assistant_tab`), which patches the URL.
  """

  use AlterneraProxyWeb, :live_component

  alias AlterneraProxyWeb.TenantShow.{
    AssistantSection,
    ContextSection,
    ConventionsSection,
    RecipesSection
  }

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(:id, assigns.id)
     |> assign(:tenant, assigns.tenant)
     |> assign(:current_user, assigns.current_user)
     |> assign(:is_tenant_admin, Map.get(assigns, :is_tenant_admin, false))
     |> assign(:active, Map.get(assigns, :active, "settings"))
     |> assign(:recipe_from, Map.get(assigns, :recipe_from))}
  end
end
