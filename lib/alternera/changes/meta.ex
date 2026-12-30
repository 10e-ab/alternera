defmodule Alternera.Changes.Meta do
  @moduledoc """
  What a test or pipeline change event says about the write, beyond the
  record id: what happened, the record's name, who made it, through what,
  from which page, and when (spec 061).

  The events are `{:test_changed, tenant_id, id, meta}` /
  `{:tests_deleted, tenant_id, [id], meta}` on `"tests:<tenant_id>"`
  (`Testing.Changes.BroadcastTestChange`) and `{:pipeline_changed, tenant_id,
  id, meta}` / `{:pipelines_deleted, tenant_id, [id], meta}` on
  `"pipelines:<tenant_id>"` (`Pipelines.Changes.ClearCacheAfterChange`). The
  open Tests and Pipelines lists reload and mark what changed from them; an
  editing session (`Editing.Kind.outside/3`) follows its own record.

    * `action` — `:created`, `:updated` or `:destroyed`.
    * `name` — the record's name when written, so a deleted record can still
      be named; nil when the write did not load it (a bulk caller's narrow
      select).
    * `actor_id`, `actor_name`, `via` — the user behind the write and how it
      was made: `:assistant` (the assistant's conversation key), `:api_key`
      (an MCP client or a JSON:API key), `:user`, or `:system` (no user).
    * `origin` — the process that asked for the write, from the changeset
      context's `:change_origin`. A list page passes its own pid, and an
      editing session the pid of the participant that saved, so the page that
      made a change does not mark it as someone else's. nil when not given.
    * `at` — when the event was built (UTC).
  """

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.SystemActor

  @enforce_keys [:action, :via, :at]
  defstruct [:action, :name, :actor_id, :actor_name, :via, :origin, :at]

  @type via :: :user | :assistant | :api_key | :system

  @type t :: %__MODULE__{
          action: :created | :updated | :destroyed,
          name: String.t() | nil,
          actor_id: String.t() | nil,
          actor_name: String.t() | nil,
          via: via(),
          origin: pid() | nil,
          at: DateTime.t()
        }

  @doc """
  The meta of a write of `record` through `changeset`. The actor is read as
  AshPaperTrail reads it, from the changeset's private context, falling back
  to `opts[:actor]` (the change's own context actor): a caller may hand the
  actor to `Ash.update/2` rather than to `for_update/4`.
  """
  @spec from_changeset(Ash.Changeset.t(), map(), keyword()) :: t()
  def from_changeset(changeset, record, opts \\ []) do
    actor = get_in(changeset.context, [:private, :actor]) || opts[:actor]

    %__MODULE__{
      action: action(changeset.action.type),
      name: name(record),
      actor_id: actor_id(actor),
      actor_name: actor_name(actor),
      via: via(actor),
      origin: origin(changeset.context[:change_origin]),
      at: DateTime.utc_now()
    }
  end

  @doc """
  The name a write is shown under. The assistant's conversation key reads
  "Assistant for <person>", any other named API key is its name, a person is
  shown by name (`MemberName`). nil for no actor, the system actor, or an actor
  with neither.
  """
  @spec actor_name(term()) :: String.t() | nil
  def actor_name(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) ->
        "Assistant for " <> (person_name(actor) || "someone")

      %{name: name} when is_binary(name) and name != "" ->
        name

      _ ->
        person_name(actor)
    end
  end

  @doc "How the write was made (see the moduledoc)."
  @spec via(term()) :: via()
  def via(nil), do: :system
  def via(%SystemActor{}), do: :system

  def via(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> :assistant
      %{} -> :api_key
      nil -> :user
    end
  end

  defp action(:create), do: :created
  defp action(:update), do: :updated
  defp action(:destroy), do: :destroyed

  defp name(%{name: name}) when is_binary(name), do: name
  defp name(_record), do: nil

  defp actor_id(%SystemActor{}), do: nil
  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_actor), do: nil

  defp origin(pid) when is_pid(pid), do: pid
  defp origin(_), do: nil

  defp person_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp person_name(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp person_name(_actor), do: nil
end
