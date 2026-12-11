defmodule Alternera.Pipelines.PluginSwitchesTest do
  @moduledoc """
  `Pipelines.PluginSwitches`: a plugin turned off for the installation or a
  tenant is refused in a write, offered nowhere and unavailable at run
  time, and a pin from the installation settings file wins over both.

  A write puts the test's own rows into a `ScopedEnv` override of the test
  process, so the tests run side by side.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginSwitches
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.StepKinds
  alias Alternera.TestHelpers

  @fail_step %{"plugin" => "fail", "settings" => %{"message" => "no"}}

  setup do
    {:ok, one: TestHelpers.create_tenant().id, two: TestHelpers.create_tenant().id}
  end

  # "respond" at the installation: no other test file writes that row, so
  # async tests do not wait on each other's unique-index lock.
  test "on unless turned off; the installation's switch wins over the tenant's", ctx do
    assert PluginSwitches.enabled?("respond", ctx.one)

    assert :ok = PluginSwitches.turn_off("respond", ctx.one, "admin@example.com")
    assert PluginSwitches.off_reason("respond", ctx.one) == :tenant
    assert PluginSwitches.enabled?("respond", ctx.two)
    assert PluginSwitches.enabled?("respond", nil)

    # Again is no error: the row is upserted.
    assert :ok = PluginSwitches.turn_off("respond", ctx.one, "other@example.com")
    assert {:ok, [%{turned_off_by: "other@example.com"}]} = PluginSwitches.rows(ctx.one)

    assert :ok = PluginSwitches.turn_off("respond", nil, "root@example.com")
    assert PluginSwitches.off_reason("respond", ctx.two) == :installation
    assert PluginSwitches.off_reason("respond", ctx.one) == :installation

    assert :ok = PluginSwitches.turn_on("respond", nil)
    assert PluginSwitches.enabled?("respond", ctx.two)
    assert PluginSwitches.off_reason("respond", ctx.one) == :tenant

    assert :ok = PluginSwitches.turn_on("respond", ctx.one)
    assert PluginSwitches.enabled?("respond", ctx.one)
    assert {:ok, []} = PluginSwitches.rows(ctx.one)
  end

  test "a pin from the installation settings wins, and refuses a switch", ctx do
    Alternera.ScopedEnv.put_test_override(:plugin_pins, %{"fail" => false, "set" => true})

    assert PluginSwitches.off_reason("fail", ctx.one) == :configuration
    assert {:error, :pinned} = PluginSwitches.turn_off("set", nil, "root@example.com")
    assert {:error, :pinned} = PluginSwitches.turn_on("fail", nil)
    assert PluginSwitches.enabled?("set", ctx.one)
  end

  test "an id no plugin of the build has is refused", ctx do
    assert {:error, :unknown_plugin} = PluginSwitches.turn_off("nothing_here", ctx.one, nil)
  end

  test "a plugin turned off is offered to neither the picker nor the assistant", ctx do
    :ok = PluginSwitches.turn_off("fail", ctx.one, nil)

    refute Enum.any?(StepKinds.offered(ctx.one), &(StepKinds.meta(&1).id == "fail"))
    assert Enum.any?(StepKinds.offered(ctx.two), &(StepKinds.meta(&1).id == "fail"))
    refute Enum.any?(Catalogue.plugins(ctx.one), &(&1.id == "fail"))
    refute Enum.any?(Catalogue.installed(ctx.one), &(&1.id == "fail"))
    assert Enum.any?(Catalogue.plugins(), &(&1.id == "fail"))
  end

  test "a write with a new step of it is refused; a stored one is kept and unavailable", ctx do
    {:ok, pipeline} =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.one,
        name: "fails",
        host_pattern: "api.example.com",
        implementation: [Map.put(@fail_step, "id", "boom")]
      })
      |> Ash.create(authorize?: false, tenant: ctx.one)

    :ok = PluginSwitches.turn_off("fail", ctx.one, nil)

    assert {:error, %Ash.Error.Invalid{} = error} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{
               before: [%{"plugin" => "fail", "settings" => %{"message" => "new"}}]
             })
             |> Ash.update(authorize?: false, tenant: ctx.one)

    assert Exception.message(error) =~ ~s{plugin "fail" is turned off for this tenant}

    # The stored step stays when the write changes something else.
    assert {:ok, _pipeline} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{name: "still fails"})
             |> Ash.update(authorize?: false, tenant: ctx.one)

    capture_log(fn ->
      assert %{flow: %{call: %{request: [%{module: nil, error: [message]}]}}} =
               Runner.prepare(%{implementation: [@fail_step]}, %{tenant_id: ctx.one})

      assert message == ~s{plugin "fail" is turned off for this tenant}
    end)
  end
end
