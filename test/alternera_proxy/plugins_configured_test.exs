defmodule AlterneraProxy.PluginsConfiguredTest do
  @moduledoc """
  A plugin listed under `:alternera_proxy, :plugins` is installed after the
  built-in ones and is not part of `shipped/0`; the boot check refuses a
  module that is not a plugin and an id that is taken.

  async: false — it switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Plugins
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepBodies

  defmodule Outside do
    use AlterneraProxy.Plugin,
      id: "outside_plugin",
      name: "Outside",
      description: "Lives outside the built-in list."

    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "outside"
  end

  defmodule Duplicate do
    use AlterneraProxy.Plugin,
      id: "script",
      name: "Duplicate",
      description: "Reuses a built-in id."

    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "duplicate"
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :plugins)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :plugins, previous),
        else: Application.delete_env(:alternera_proxy, :plugins)
    end)
  end

  defp configure(plugins), do: Application.put_env(:alternera_proxy, :plugins, plugins)

  test "a configured plugin is installed after the built-in ones, not shipped" do
    configure([Outside])

    assert List.last(Plugins.all()) == Outside
    assert {:ok, Outside} = Plugins.fetch("outside_plugin")
    assert Outside in Plugins.available()
    refute Outside in Plugins.shipped()
  end

  test "the boot check passes with nothing or a real plugin configured" do
    assert :ok = Plugins.check_configured!()

    configure([Outside])
    assert :ok = Plugins.check_configured!()
  end

  test "the boot check refuses a module that is not a plugin" do
    configure([Enum])
    assert_raise ArgumentError, ~r/Enum .* is not a plugin/, &Plugins.check_configured!/0
  end

  test "the boot check refuses a module that does not exist" do
    configure([AlterneraProxy.NoSuchPlugin])
    assert_raise ArgumentError, ~r/is not a plugin/, &Plugins.check_configured!/0
  end

  test "the boot check refuses an id that is taken" do
    configure([Duplicate])
    assert_raise ArgumentError, ~r/reuse the ids \["script"\]/, &Plugins.check_configured!/0
  end

  test "the editor of a configured plugin is the LiveComponent it names" do
    assert StepBodies.step_editor(Outside) == Outside
  end
end
