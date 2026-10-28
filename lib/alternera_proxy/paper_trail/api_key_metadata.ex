defmodule AlterneraProxy.PaperTrail.ApiKeyMetadata do
  @moduledoc """
  Hands the name of the API key behind a save to AshPaperTrail, so the version
  row records the key and not only the user who owns it.

  An MCP agent acts as its key's owner; `belongs_to_actor :user` alone would
  show every agent save as a save by that person. When the actor carries a key
  (`AlterneraProxy.Accounts.ApiKey.from_actor/1`) with a non-empty name, the
  change merges `api_key_name` into `paper_trail_metadata` in the changeset
  context, which the resources declare as a `metadata` attribute. Actors
  without a key, or with an unnamed one, leave the context untouched and the
  column stays nil. `atomic/3` adds the same hook, so atomic and bulk
  updates record it too.
  """
  use Ash.Resource.Change

  alias AlterneraProxy.Accounts.ApiKey

  @impl true
  def change(changeset, _opts, context), do: put_metadata(changeset, context)

  @impl true
  def atomic(changeset, _opts, context), do: {:ok, put_metadata(changeset, context)}

  # The actor is read when the action runs, as AshPaperTrail reads it: a
  # caller may hand it to `Ash.update/2` rather than to `for_update/4`.
  defp put_metadata(changeset, context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      actor = get_in(changeset.context, [:private, :actor]) || context.actor

      case ApiKey.from_actor(actor) do
        %{name: name} when is_binary(name) and name != "" ->
          existing = changeset.context[:paper_trail_metadata] || %{}

          Ash.Changeset.set_context(changeset, %{
            paper_trail_metadata: Map.put(existing, :api_key_name, name)
          })

        _no_named_key ->
          changeset
      end
    end)
  end
end
