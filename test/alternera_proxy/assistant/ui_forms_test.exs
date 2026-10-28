defmodule AlterneraProxy.Assistant.UiFormsTest do
  @moduledoc """
  The forms the assistant may fill (spec 058, R4/R5): which fields, derived
  from the tenant's settings groups and ToolScope, and how a proposal's
  values are checked.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Assistant.ToolScope
  alias AlterneraProxy.Assistant.UiForms
  alias AlterneraProxyWeb.TenantShow.SettingsTab

  @levels [:config_only, :masked, :unmasked]

  defp tenant(attrs \\ %{}), do: struct(Tenant, attrs)

  test "every form is a section of the settings tab, and every field a settings attribute" do
    for name <- UiForms.names() do
      {:ok, {section, _label, fields}} = UiForms.fetch(name)
      assert section in SettingsTab.sections(), "#{name}: no such settings section"

      for field <- fields do
        assert UiForms.tool_for(field), "#{name}: #{field} is in no settings field group"
      end
    end
  end

  test "a field's tool is a declared MCP tool" do
    declared = AlterneraProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

    for name <- UiForms.names(),
        {:ok, {_section, _label, fields}} = UiForms.fetch(name),
        field <- fields do
      assert UiForms.tool_for(field) in declared, "#{field}: #{UiForms.tool_for(field)}"
    end
  end

  test "no fillable field is written by a tool the assistant never gets" do
    for level <- @levels,
        name <- UiForms.names(),
        field <- UiForms.fillable_fields(name, level) do
      refute UiForms.tool_for(field) in ToolScope.never_for_assistant(),
             "#{field} is fillable but #{UiForms.tool_for(field)} is never offered"
    end
  end

  test "masking, redaction and the assistant's own data access are never fillable" do
    for level <- @levels do
      assert UiForms.fillable_fields("tenant_settings.masking", level) == []
      assert UiForms.fillable_fields("tenant_settings.redaction", level) == []
      refute UiForms.fillable_field?("assistant_data_access", level)
    end
  end

  test "the configuration forms are fillable at every level" do
    for level <- @levels do
      assert "rate_limit_http_per_second" in UiForms.fillable_fields(
               "tenant_settings.rate_limits",
               level
             )

      assert "monitor_max_scan_rows" in UiForms.fillable_fields("tenant_settings.monitor", level)
      assert "recording_mode" in UiForms.fillable_fields("tenant_settings.proxy", level)
    end
  end

  describe "prepare/4" do
    test "casts accepted values and refuses the rest with a reason" do
      assert {:ok, prepared} =
               UiForms.prepare(
                 "tenant_settings.rate_limits",
                 %{
                   "rate_limit_http_per_second" => 50,
                   "rate_limit_http_per_minute" => "nope",
                   "assistant_data_access" => "unmasked",
                   "name" => "x"
                 },
                 tenant(%{rate_limit_http_per_second: 100}),
                 :config_only
               )

      assert prepared.section == "rate_limits"
      assert prepared.values == %{rate_limit_http_per_second: 50}

      assert [%{field: "rate_limit_http_per_second", old: "100", new: "50"}] = prepared.changes

      refused = Map.new(prepared.refused)
      assert refused["rate_limit_http_per_minute"] =~ "not a valid value"
      assert refused["assistant_data_access"] == "not a field of this form"
      assert refused["name"] == "not a field of this form"
    end

    test "refuses a value outside an enum's choices" do
      assert {:error, message} =
               UiForms.prepare(
                 "tenant_settings.proxy",
                 %{"recording_mode" => "everything"},
                 tenant(),
                 :config_only
               )

      assert message =~ "recording_mode"
    end

    test "an empty value shows as (empty)" do
      assert {:ok, %{changes: [change]}} =
               UiForms.prepare(
                 "tenant_settings.monitor",
                 %{"monitor_max_scan_rows" => 5000},
                 tenant(),
                 :config_only
               )

      assert change == %{field: "monitor_max_scan_rows", old: "(empty)", new: "5000"}
    end

    test "a masking proposal leaves nothing to fill" do
      assert {:error, message} =
               UiForms.prepare(
                 "tenant_settings.masking",
                 %{"assistant_data_access" => "unmasked"},
                 tenant(),
                 :unmasked
               )

      assert message =~ "may not fill"
    end

    test "an unknown form names the forms" do
      assert {:error, message} = UiForms.prepare("admin.users", %{}, tenant(), :config_only)
      assert message =~ "tenant_settings.rate_limits"
    end
  end
end
