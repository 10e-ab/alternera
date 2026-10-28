defmodule AlterneraProxy.Testing.Changes.NormalizeHostPattern do
  @moduledoc """
  Stores a test's any-host `host_pattern` (`"*"`, `".*"`, `"^.*$"`) as
  `nil`, the one spelling of "any host" (`AlterneraProxy.HostPattern.parse/1`
  reads all of them as `:any`). Any other value is left to
  `AlterneraProxy.Testing.Validations.HostPattern`.
  """
  use Ash.Resource.Change

  alias AlterneraProxy.HostPattern

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :host_pattern) do
      {:ok, pattern} when is_binary(pattern) ->
        case HostPattern.parse(pattern) do
          {:ok, :any} -> Ash.Changeset.force_change_attribute(changeset, :host_pattern, nil)
          _ -> changeset
        end

      _ ->
        changeset
    end
  end
end
