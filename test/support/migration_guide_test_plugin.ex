defmodule AlterneraProxy.MigrationGuideTestPlugin do
  @moduledoc """
  A plugin that ships a migration guide (`use AlterneraProxy.Plugin,
  migration_guides: "…"`), for the tests of `Assistant.MigrationGuides`.
  It is not installed: a test reads its guides with
  `MigrationGuides.plugin_guides/1`.
  """

  use AlterneraProxy.Plugin,
    id: "guide_test",
    name: "Guide test",
    description: "Ships a migration guide, for the SDK's tests.",
    feature: nil,
    migration_guides: "fixtures/migration_guides_plugin.md"

  @impl true
  def init(settings), do: {:ok, settings || %{}}

  @impl true
  def editor, do: {:builtin, :close}

  @impl true
  def describe(_settings), do: "Ships a migration guide"

  @impl true
  def request(request, _opts, _context), do: {:cont, request}
end
