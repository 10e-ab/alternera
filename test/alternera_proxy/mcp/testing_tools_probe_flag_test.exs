defmodule AlterneraProxy.Mcp.TestingToolsProbeFlagTest do
  @moduledoc """
  The MCP `list_tests` tool does not return probes while the unfinished
  Probes feature is flagged off (`Features.probes_enabled?/0`), even when
  asked for `type: "probe"`; with the flag on it returns them.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Testing.Test

  setup do
    tenant = create_tenant()

    for {name, attrs} <- [
          {"Flag Mock", %{type: :mock}},
          {"Flag Probe", %{type: :probe, target_url: "https://api.example.com/health"}}
        ] do
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(%{tenant_id: tenant.id, name: name, status_code: 200}, attrs),
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  defp list_names(tenant, args) do
    {:ok, result} =
      TestingTools
      |> Ash.ActionInput.for_action(:list_tests, args,
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant.id
      )
      |> Ash.run_action()

    result |> tests_of() |> Enum.map(&(&1[:name] || &1["name"])) |> Enum.sort()
  end

  defp tests_of(%{tests: tests}), do: tests
  defp tests_of(%{"tests" => tests}), do: tests
  defp tests_of(tests) when is_list(tests), do: tests

  test "with probes off, probes are left out — also when asked for by type", %{tenant: tenant} do
    set_feature_flag(:probes_enabled, false)

    assert list_names(tenant, %{}) == ["Flag Mock"]
    assert list_names(tenant, %{type: "probe"}) == []
  end

  test "with probes on, probes are listed", %{tenant: tenant} do
    set_feature_flag(:probes_enabled, true)

    assert list_names(tenant, %{}) == ["Flag Mock", "Flag Probe"]
    assert list_names(tenant, %{type: "probe"}) == ["Flag Probe"]
  end
end
