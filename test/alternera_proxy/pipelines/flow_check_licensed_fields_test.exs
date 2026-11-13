defmodule AlterneraProxy.Pipelines.FlowCheckLicensedFieldsTest do
  @moduledoc """
  A field gated on a licence feature of its own (`feature:` in the schema:
  Configuration's proxy keys) may not be set by a step being written
  without the feature. A stored step of the plugin that sets the same
  values lets them stay while the rest of the step changes; the `plugins`
  key is in every edition.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugins.Configuration

  defp config(settings), do: %{"plugin" => "configuration", "settings" => settings}

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages(_ok), do: []

  defp unlicensed(_context) do
    Licensing.put_test_override(:features, %{configuration_plugin: false})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
  end

  describe "without the feature" do
    setup :unlicensed

    test "Configuration stays usable" do
      assert StepKinds.licensed?(Configuration)
      assert "timeout_ms" in Enum.map(StepKinds.unlicensed_fields(Configuration), &elem(&1, 0))
      refute "plugins" in Enum.map(StepKinds.unlicensed_fields(Configuration), &elem(&1, 0))
    end

    test "a step setting only plugins is accepted" do
      step = config(%{"plugins" => %{"fail" => %{"status" => 418}}})
      assert {:ok, _} = FlowCheck.check(%{"before" => [step]}, %{})
    end

    test "a new proxy key is refused, naming the keys and the feature" do
      step = config(%{"timeout_ms" => 2000, "retry_policy" => "safe"})

      assert [message] = messages(FlowCheck.check(%{"before" => [step]}, %{}))
      assert message =~ "retry_policy, timeout_ms need the configuration_plugin licence feature"
    end

    test "an empty proxy key is not a value and passes" do
      assert {:ok, _} = FlowCheck.check(%{"before" => [config(%{"redact_headers" => []})]}, %{})
    end

    test "a stored step's proxy keys may stay while its plugins change" do
      stored = config(%{"timeout_ms" => 2000})
      written = config(%{"timeout_ms" => 2000, "plugins" => %{"fail" => %{"status" => 418}}})

      assert {:ok, _} =
               FlowCheck.check(%{"before" => [written]}, %{"before" => [stored]})
    end

    test "a changed proxy key of a stored step is refused" do
      stored = config(%{"timeout_ms" => 2000})
      written = config(%{"timeout_ms" => 3000})

      assert [message] =
               messages(FlowCheck.check(%{"before" => [written]}, %{"before" => [stored]}))

      assert message =~ "timeout_ms needs the configuration_plugin licence feature"
    end
  end

  test "with the feature a proxy key is accepted" do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    assert StepKinds.unlicensed_fields(Configuration) == []
    assert {:ok, _} = FlowCheck.check(%{"before" => [config(%{"timeout_ms" => 2000})]}, %{})
  end
end
