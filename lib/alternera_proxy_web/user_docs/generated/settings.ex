defmodule AlterneraProxyWeb.UserDocs.Generated.Settings do
  @moduledoc """
  The `reference-settings` page of the user guide: one section per tenant
  settings group of `AlterneraProxy.Accounts.Tenant.settings_field_groups/0`,
  in that order, with a row per field taken from the Ash attribute (type,
  constraints, default, description) and the licensed feature that gates it,
  if any (`Tenant.licensed_settings_gates/0`). Emitted as Markdown at compile time
  and built by `AlterneraProxyWeb.UserDocs`. Contract:
  `specs/039-user-guide-full/contracts/generated-reference.md`.
  """

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxyWeb.UserDocs.Generated.Markdown
  alias Ash.Resource.Info

  # One title per group; the test asserts the map covers every group.
  @group_titles %{
    basic: "Basic",
    masking: "Masking",
    recording: "Recording",
    protocol: "Protocol",
    retention: "Retention",
    rate_limits: "Rate limits",
    pool: "Connection pool",
    storage: "Storage",
    monitor: "Monitor",
    connection_quota: "Connection quota",
    store: "Pipeline store and cache",
    schedules: "Pipeline schedules",
    async: "Async runs",
    testing: "Testing",
    tree_views: "Tree views",
    reverse_proxy: "Reverse proxy"
  }

  @doc "The heading a settings group renders under."
  @spec group_title(atom()) :: String.t()
  def group_title(group), do: Map.fetch!(@group_titles, group)

  @doc "Settings fields whose attribute has no `description` (they render an empty cell)."
  @spec fields_without_description() :: [atom()]
  def fields_without_description do
    for {_group, _action, fields} <- Tenant.settings_field_groups(),
        field <- fields,
        attribute(field).description in [nil, ""],
        do: field
  end

  @doc "The complete page, front matter included."
  @spec markdown() :: String.t()
  def markdown do
    Markdown.front_matter(
      title: "Tenant settings",
      section: "Reference",
      order: 10,
      summary: "Every tenant setting by group: type, default and what it does."
    ) <>
      """
      The tenant's **Configuration** tab shows these settings as one card per
      group; [tenant settings](tenant-settings.md) explains how the groups
      fit together. This page is generated from the tenant resource, so the
      types and defaults are the ones in force in this build. A field with
      a feature in the **Gate** column can only leave its default where
      that [feature](reference-licensing.md) is licensed; every other field
      needs no licence.

      """ <>
      Enum.map_join(Tenant.settings_field_groups(), "", &group_section/1)
  end

  defp group_section({group, _action, fields}) do
    gates = field_gates()

    rows =
      for field <- fields do
        attr = attribute(field)

        [
          Markdown.code(field),
          Markdown.type_name(attr.type, attr.constraints),
          Markdown.default_value(attr.default),
          gate_cell(gates[field]),
          attr.description || ""
        ]
      end

    # A group whose every field is gated gets the badge on its heading; the
    # builder drops the marker from the heading id.
    marker = if Enum.all?(fields, &Map.has_key?(gates, &1)), do: " [pro]", else: ""

    "## #{group_title(group)}#{marker}\n\n" <>
      Markdown.table(["Field", "Type", "Default", "Gate", "Description"], rows)
  end

  # field => licensed feature, from the one table the policies read, plus the
  # one gate that is a validation rather than a field policy: turning
  # `reverse_proxy_enabled` on needs `:reverse_proxy`.
  defp field_gates do
    for {feature, fields} <- Tenant.licensed_settings_gates(),
        field <- fields,
        into: %{reverse_proxy_enabled: :reverse_proxy},
        do: {field, feature}
  end

  defp gate_cell(nil), do: ""
  defp gate_cell(feature), do: Markdown.code(feature)

  defp attribute(field) do
    Info.attribute(Tenant, field) ||
      raise ArgumentError, "settings field #{inspect(field)} is not a Tenant attribute"
  end
end
