defmodule Alternera.ExportImport.SettingsCoverageTest do
  @moduledoc """
  Guards that keep every tenant-settings surface in step with the Tenant
  resource's field groups, `Tenant.settings_field_groups/0`.

  Adding a setting used to mean touching the resource, the exporter, the MCP
  tool and the UI by hand, and forgetting one was silent: four whole groups
  (redaction, testing, monitor, reverse proxy) were missing from the export
  and two from MCP before these tests existed. Each test fails with the names
  of the fields or groups that were forgotten.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.ExportImport.Exporter
  alias Alternera.Mcp.SettingsTools
  alias Alternera.TestHelpers

  # Identity, not settings: importing them would rename or disable the
  # destination tenant. Nothing else may be added here without a reason of
  # the same weight.
  @not_exported [:name, :disabled]

  describe "export sections" do
    test "every Tenant settings field is carried by exactly one export section" do
      tenant = TestHelpers.create_tenant()

      exported_keys =
        tenant
        |> Exporter.export_settings()
        # The assistant sections carry the tenant's own texts for what the
        # assistant reads (`Assistant.ContextOverride`, by part) and the
        # items it turned off (`Assistant.ContextSwitch`), not Tenant fields.
        |> Enum.reject(fn {name, _value} -> name in ["assistant", "assistant_switches"] end)
        |> Enum.filter(fn {_name, value} -> is_map(value) end)
        |> Enum.flat_map(fn {_name, section} -> Map.keys(section) end)

      expected = Enum.map(Tenant.settings_fields() -- @not_exported, &Atom.to_string/1)

      missing = expected -- exported_keys
      # The interval goes with the retentions as their unit: an import converts
      # them by it and never sets it.
      unknown = Enum.uniq(exported_keys) -- ["partition_interval" | expected]
      duplicated = exported_keys -- Enum.uniq(exported_keys)

      assert missing == [],
             "Tenant settings fields that no export section carries: #{inspect(missing)}"

      assert unknown == [],
             "export keys that are not Tenant settings fields: #{inspect(unknown)}"

      assert duplicated == [],
             "fields carried by more than one export section: #{inspect(duplicated)}"
    end

    test "the identity pair really is excluded, not merely forgotten" do
      for field <- @not_exported do
        assert field in Tenant.settings_fields(),
               "#{field} is no longer a Tenant settings field; drop it from @not_exported"
      end
    end
  end

  describe "MCP settings tools" do
    test "every Tenant field group has an update_tenant_<group> tool whose arguments are the group's fields" do
      problems =
        Enum.flat_map(Tenant.settings_field_groups(), fn {group, _action, fields} ->
          tool = :"update_tenant_#{group}"

          case Ash.Resource.Info.action(SettingsTools, tool) do
            nil ->
              ["#{group}: SettingsTools has no #{tool} action"]

            action ->
              arguments = Enum.map(action.arguments, & &1.name)
              missing = fields -- arguments
              extra = arguments -- fields

              Enum.reject(
                [
                  missing != [] && "#{tool} lacks arguments for #{inspect(missing)}",
                  extra != [] && "#{tool} accepts #{inspect(extra)}, which are not in the group"
                ],
                &(&1 == false)
              )
          end
        end)

      assert problems == [], Enum.join(problems, "\n")
    end

    test "every settings tool is registered in the MCP domain and allowed through the router" do
      tools =
        [:get_tenant_settings] ++
          Enum.map(Tenant.settings_field_groups(), fn {group, _, _} ->
            :"update_tenant_#{group}"
          end)

      registered = Alternera.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)
      allowed = router_tool_allowlist()

      assert tools -- registered == [],
             "settings tools not registered in Alternera.Mcp: #{inspect(tools -- registered)}"

      assert tools -- allowed == [],
             "settings tools missing from the router's MCP allowlist: #{inspect(tools -- allowed)}"
    end
  end

  # The MCP endpoint only exposes the tools named in the `forward` plug's
  # `tools:` option; a tool registered in the domain but absent there is
  # invisible to every client (`update_tenant_reverse_proxy` was, for a while).
  defp router_tool_allowlist do
    AlterneraWeb.Router.__routes__()
    |> Enum.find(&(&1.plug == AlterneraWeb.Plugs.McpNormalizeInput))
    |> Map.fetch!(:plug_opts)
    |> Keyword.fetch!(:tools)
  end
end
