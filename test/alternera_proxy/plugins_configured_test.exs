defmodule AlterneraProxy.PluginsConfiguredTest do
  @moduledoc """
  A plugin listed under `:alternera_proxy, :plugins` is installed after the
  built-in ones and is not part of `shipped/0`; the boot check refuses a
  module that is not a plugin and an id that is taken.

  async: false — it switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepBodies

  defmodule OutsideEditor do
    use Phoenix.LiveComponent

    def render(assigns), do: ~H"<div id={@id}></div>"
  end

  defmodule LacksCallbacks do
    def __plugin__, do: %{id: "lacks_callbacks", sdk: 1, sdk_pinned?: true}
  end

  defmodule Outside do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "outside_plugin",
      name: "Outside",
      description: "Lives outside the built-in list."

    def init(settings), do: {:ok, settings}
    def editor, do: OutsideEditor
    def describe(_settings), do: "outside"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  defmodule Duplicate do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "script",
      name: "Duplicate",
      description: "Reuses a built-in id."

    def init(settings), do: {:ok, settings}
    def editor, do: OutsideEditor
    def describe(_settings), do: "duplicate"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  defmodule BorrowedEditor do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "borrowed_editor",
      name: "Borrowed editor",
      description: "Names a built-in editor the proxy has none of."

    def init(settings), do: {:ok, settings}
    def editor, do: {:builtin, :no_such_editor}
    def describe(_settings), do: "borrowed editor"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  defmodule Unpinned do
    use AlterneraProxy.Plugin,
      id: "unpinned",
      name: "Unpinned",
      description: "Names no SDK major."

    def init(settings), do: {:ok, settings}
    def editor, do: OutsideEditor
    def describe(_settings), do: "unpinned"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  defmodule OtherMajor do
    use AlterneraProxy.Plugin,
      id: "other_major",
      name: "Other major",
      description: "Written against another SDK major.",
      sdk: 999

    def init(settings), do: {:ok, settings}
    def editor, do: OutsideEditor
    def describe(_settings), do: "other major"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  defmodule NoEditor do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "no_editor",
      name: "No editor",
      description: "Names a module that is no LiveComponent."

    def init(settings), do: {:ok, settings}
    def editor, do: Enum
    def describe(_settings), do: "no editor"
    def call(_inputs, _opts, _context), do: {:ok, []}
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

    assert List.last(PluginRegistry.all()) == Outside
    assert {:ok, Outside} = PluginRegistry.fetch("outside_plugin")
    assert Outside in PluginRegistry.available()
    refute Outside in PluginRegistry.shipped()
  end

  test "the boot check passes with nothing or a real plugin configured" do
    assert :ok = PluginRegistry.check_configured!()

    configure([Outside])
    assert :ok = PluginRegistry.check_configured!()
  end

  test "the boot check names what a hand-written plugin lacks" do
    configure([LacksCallbacks])

    assert_raise ArgumentError,
                 ~r/LacksCallbacks .* lacks .*init\/1/,
                 &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses a module that is not a plugin" do
    configure([Enum])
    assert_raise ArgumentError, ~r/Enum .* is not a plugin/, &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses a module that does not exist" do
    configure([AlterneraProxy.NoSuchPlugin])
    assert_raise ArgumentError, ~r/is not a plugin/, &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses an id that is taken" do
    configure([Duplicate])

    assert_raise ArgumentError,
                 ~r/reuse the ids \["script"\]/,
                 &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses a plugin written against another SDK major" do
    configure([OtherMajor])

    assert_raise ArgumentError,
                 ~r/plugin SDK 999; this proxy implements/,
                 &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses a plugin that names no SDK major" do
    configure([Unpinned])

    assert_raise ArgumentError,
                 ~r/names no SDK major: add sdk: 1/,
                 &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses a built-in editor id the proxy has none of" do
    configure([BorrowedEditor])

    assert_raise ArgumentError,
                 ~r/the built-in editor :no_such_editor, which the proxy has none of/,
                 &PluginRegistry.check_configured!/0
  end

  test "the boot check refuses an editor module that is no LiveComponent" do
    configure([NoEditor])
    assert_raise ArgumentError, ~r/Enum as its editor/, &PluginRegistry.check_configured!/0
  end

  test "the editor of a configured plugin is the LiveComponent it names" do
    assert StepBodies.step_editor(Outside) == OutsideEditor
  end

  # The suite is built with no configured plugin, so any runtime list
  # differs from the build's.
  test "the build check refuses a runtime list that differs from the build's" do
    assert :ok = PluginRegistry.check_build!()

    configure([Outside])

    assert_raise ArgumentError,
                 ~r/differ from the ones this build/,
                 &PluginRegistry.check_build!/0
  end
end
