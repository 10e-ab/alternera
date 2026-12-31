defmodule AlterneraWeb.TenantShow.Groups do
  @moduledoc """
  The tenant page's nine groups and the sections in each.

  A group is one page with its sections stacked; the sidebar lists the
  groups, and the open one's sections under it. A section keeps the id it had
  as a page of its own, and that id is what `?tenants_tab=` carries: it opens
  the section's group at the section, so an old link, a notification and a
  guide link still land on what they name.

  The settings pages of `TenantShow.SettingsTab` that share a group are one
  form (`form_pages/1`), so a group has one save bar. `blocks/2` is the order a
  group is drawn in: that form as `:form`, and every other section by its id.
  """

  alias Alternera.Licensing

  @groups [
    {"general", "General", "hero-home"},
    {"proxy", "Proxy", "hero-cog-6-tooth"},
    {"reverse_proxy", "Reverse proxy", "hero-globe-alt"},
    {"clients", "Clients", "hero-computer-desktop"},
    {"certificates", "Certificates", "hero-document-check"},
    {"testing", "Testing", "hero-beaker"},
    {"releases", "Releases", "hero-square-3-stack-3d"},
    {"operations", "Operations", "hero-circle-stack"},
    {"assistant", "Assistant", "hero-sparkles"}
  ]

  # In the order they are drawn: id, group, what the navigation calls it.
  @sections [
    {"overview", "general", "Overview"},
    {"features", "general", "Features"},
    {"members", "general", "Members"},
    {"api", "general", "Member API keys"},
    {"history", "general", "History"},
    {"settings", "proxy", "Settings"},
    {"privacy", "proxy", "Privacy"},
    {"rate_limits", "proxy", "Rate limits"},
    {"plugins", "proxy", "Plugins"},
    {"reverse_sites", "reverse_proxy", "Sites"},
    {"clients", "clients", "Clients"},
    {"tokens", "clients", "Tokens"},
    {"usage_plans", "clients", "Usage plans"},
    {"certificates", "certificates", "Domain"},
    {"client_certificates", "certificates", "Upstream identity"},
    {"ssl_verification", "certificates", "Verification"},
    {"key_exchange", "certificates", "Key exchange"},
    {"automock", "testing", "Auto-mock and staleness"},
    {"simulator", "testing", "Simulator"},
    {"variables", "testing", "Variables"},
    {"authorization", "testing", "Authorization"},
    {"environments", "releases", "Environments"},
    {"git_repository", "releases", "Git repository"},
    {"storage", "operations", "Storage"},
    {"performance", "operations", "Performance"},
    {"display", "operations", "Display"},
    {"notifications", "operations", "Notifications"},
    {"assistant", "assistant", "Settings"},
    {"assistant_conventions", "assistant", "Conventions"},
    {"assistant_context", "assistant", "Context"},
    {"assistant_recipes", "assistant", "Recipes"}
  ]

  # The card a section of the settings form starts at. Storage starts at the
  # retention table, which is not in the form.
  @form_sections %{
    "overview" => "settings-card-basic",
    "settings" => "settings-card-proxy",
    "privacy" => "settings-card-masking",
    "rate_limits" => "rate-limits-card",
    "automock" => "settings-card-testing",
    "storage" => "tenant-section-storage",
    "performance" => "settings-card-pool-tuning",
    "display" => "settings-card-monitor"
  }

  @doc "The groups: `%{id, name, icon}`, in the sidebar's order."
  @spec groups() :: [%{id: String.t(), name: String.t(), icon: String.t()}]
  def groups, do: for({id, name, icon} <- @groups, do: %{id: id, name: name, icon: icon})

  @doc "Every section: `{id, group id, label}`, in the order they are drawn."
  @spec sections() :: [{String.t(), String.t(), String.t()}]
  def sections, do: @sections

  @doc "A group's name."
  @spec name(String.t()) :: String.t()
  def name(group) do
    {^group, name, _icon} = List.keyfind!(@groups, group, 0)
    name
  end

  @doc "What the navigation calls a section."
  @spec label(String.t()) :: String.t()
  def label(section) do
    {^section, _group, label} = List.keyfind!(@sections, section, 0)
    label
  end

  @doc """
  The group a section is in; nil for an id that is no section. Environments
  are in Testing while Releases is turned off: they are then only where tests
  and clients differ.
  """
  @spec group_of(String.t() | nil, map()) :: String.t() | nil
  def group_of("environments", %{releases: :hidden}), do: "testing"

  def group_of(section, _tab_modes) do
    case List.keyfind(@sections, section, 0) do
      {_id, group, _label} -> group
      nil -> nil
    end
  end

  @doc """
  The sections of a group this tenant has. `tab_modes` is the tenant page's
  own: which of the sections that can be hidden are.
  """
  @spec shown(String.t() | nil, map()) :: [String.t()]
  def shown(group, tab_modes),
    do:
      for(
        {id, _group, _label} <- @sections,
        group_of(id, tab_modes) == group and shown?(id, tab_modes),
        do: id
      )

  @doc "Whether this tenant has the section."
  @spec shown?(String.t(), map()) :: boolean()
  def shown?("members", _modes), do: Licensing.feature_enabled?(:multi_tenant)
  def shown?("api", _modes), do: Licensing.feature_enabled?(:multi_user)
  def shown?("history", _modes), do: Licensing.feature_enabled?(:version_history)
  def shown?("rate_limits", modes), do: modes.rate_limits != :hidden
  def shown?("simulator", modes), do: modes.simulator != :hidden
  def shown?("environments", modes), do: modes.environments != :hidden
  def shown?("git_repository", modes), do: modes.releases != :hidden
  def shown?("assistant" <> _, modes), do: modes.assistant != :hidden
  def shown?(_section, _modes), do: true

  @doc "The settings pages of `SettingsTab` a group draws as one form."
  @spec form_pages(String.t()) :: [String.t()]
  def form_pages(group),
    do: for({id, ^group, _label} <- @sections, is_map_key(@form_sections, id), do: id)

  @doc "What a group's page draws, top to bottom."
  @spec blocks(String.t() | nil, map()) :: [:form | String.t()]
  def blocks(group, tab_modes) do
    group
    |> shown(tab_modes)
    |> Enum.flat_map(fn
      "storage" -> ["storage", :form]
      id when is_map_key(@form_sections, id) -> [:form]
      id -> [id]
    end)
    |> Enum.uniq()
  end

  @doc "The DOM id a section starts at."
  @spec anchor(String.t()) :: String.t()
  def anchor(section), do: Map.get(@form_sections, section, "tenant-section-" <> section)
end
