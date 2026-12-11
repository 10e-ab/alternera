defmodule Alternera.InstallationTestPlugin do
  @moduledoc """
  A plugin with installation settings (`installation_schema/0`), for the
  tests of `Plugins.InstallationSettings`. It is not installed: a test
  names it in the packages it passes.
  """

  use Alternera.Plugin,
    id: "installation_test",
    name: "Installation test",
    description: "Declares installation settings, for the loader's tests."

  @impl true
  def init(settings), do: {:ok, settings || %{}}

  @impl true
  def editor, do: {:builtin, :close}

  @impl true
  def describe(_settings), do: "Declares installation settings"

  @impl true
  def call(_inputs, _opts, _context), do: {:ok, []}

  @impl true
  def installation_schema do
    [
      %{key: "root", type: :string, required: true, description: "Where it lives."},
      %{
        key: "protocol",
        type: :enum,
        required: false,
        default: :frames,
        values: [:frames, :http2],
        description: "How calls reach it."
      },
      %{
        key: "pool_max",
        type: :integer,
        required: false,
        default: 4,
        range: {1, 64},
        description: "The most members."
      },
      %{key: "token", type: :string, required: false, secret: true, description: "A token."}
    ]
  end
end
