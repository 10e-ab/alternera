defmodule AlterneraProxy.Pipelines.Changes.NormalizePrivateHost do
  @moduledoc """
  Stores a private pipeline's host as `[private]` exactly
  (`Pipelines.Private.host/0`): a write that sets `" [private] "` or any
  other spelling `Private.private?/1` reads as private stores the one
  spelling. Every reader goes through `private?/1` already; the stored
  value is what the pipeline list groups by and what the APIs and
  exports return, so it has one form.
  """
  use Ash.Resource.Change

  alias AlterneraProxy.Pipelines.Private

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :host_pattern) do
      {:ok, pattern} when is_binary(pattern) ->
        if Private.private?(pattern) and pattern != Private.host(),
          do: Ash.Changeset.force_change_attribute(changeset, :host_pattern, Private.host()),
          else: changeset

      _unchanged ->
        changeset
    end
  end
end
