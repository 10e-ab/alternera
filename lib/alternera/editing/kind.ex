defmodule Alternera.Editing.Kind do
  @moduledoc """
  What an editing session (`Editing.Session`) needs to know about the kind
  of document it edits: how to read, check and save the stored one, its
  document and diff modules, its versions and the PubSub topic that says
  it changed. One module per kind: `Editing.Kinds.Pipeline`,
  `Editing.Kinds.Test`, `Editing.Kinds.ApiDefinition`,
  `Editing.Kinds.RequestDraft`. The session itself is the same process for
  all of them.
  """

  @type document :: map()

  @doc "The Ash resource the documents are stored as."
  @callback resource() :: module()

  @doc "The resource's AshPaperTrail version resource, nil when it keeps none (`last_save/1`)."
  @callback version_resource() :: module() | nil

  @doc """
  Who saved `stored` last, and when, for a kind without a version resource:
  the record itself says it.
  """
  @callback last_save(stored :: struct()) ::
              %{version_id: nil, at: DateTime.t(), by: String.t(), by_user_id: String.t() | nil}

  @doc "The document module (`new/1`, `from_stored/1`, `to_stored/1`, `apply/2`)."
  @callback document() :: module()

  @doc "The draft's changes against `base`, with who made each (`DraftDiff.item/0`)."
  @callback draft_diff(base :: document(), draft :: document(), log :: [map()]) :: [map()]

  @doc "The live save check: messages by node id (or field)."
  @callback validate(document(), stored :: struct() | nil, tenant_id :: String.t()) ::
              %{String.t() => [String.t()]}

  @doc """
  The attributes an `:update` writes for `document`, saved over the stored
  document whose own document is `base`.
  """
  @callback update_attrs(document(), base :: document()) :: map()

  @doc """
  Checks a save would make before the action runs, on the draft, the
  stored record it saves over (nil for a new one) and the tenant; `:ok` or
  the action-shaped error.
  """
  @callback refuse_save(document(), stored :: struct() | nil, tenant_id :: String.t()) ::
              :ok | {:error, term()}

  @doc "Whether `error` is the action's stale-write refusal."
  @callback stale?(term()) :: boolean()

  @doc """
  The topic the kind's change events arrive on
  (`{changed, tenant_id, id, meta}`, `{deleted, tenant_id, [id], meta}`).
  """
  @callback topic(tenant_id :: String.t()) :: String.t()

  @doc """
  What a message on `topic/1` says about the stored record `record_id`
  (nil for a document not saved yet): `:changed`, `:deleted`, or `:other`
  for anything else, another record's write included.
  """
  @callback outside(message :: term(), tenant_id :: String.t(), record_id :: String.t() | nil) ::
              :changed | :deleted | :other

  @doc ~s|The noun the activity log and messages use ("pipeline", "test", "API definition").|
  @callback noun() :: String.t()

  @doc """
  After a save over a stored record (`before`, now `saved`): what else
  follows from it, read from the saved draft's log (`log`, the entries
  since its last save among them). Its failures are its own to log; the
  save stands.
  """
  @callback saved(before :: struct(), saved :: struct(), log :: [map()]) :: :ok

  @doc """
  The context a save sets on its changeset when other writes go with it in
  one transaction (`Session.commit/3`'s `with:`), and what follows once that
  transaction committed (`committed/2`): for a kind whose actions announce a
  change after their own transaction, that announcement.
  """
  @callback in_transaction_context() :: map()
  @callback committed(changeset :: Ash.Changeset.t(), saved :: struct()) :: :ok

  @optional_callbacks last_save: 1, saved: 3, in_transaction_context: 0, committed: 2

  @doc "The module of `kind`."
  @spec module(:pipeline | :test | :api_definition | :request_draft) :: module()
  def module(:pipeline), do: Alternera.Editing.Kinds.Pipeline
  def module(:test), do: Alternera.Editing.Kinds.Test
  def module(:api_definition), do: Alternera.Editing.Kinds.ApiDefinition
  def module(:request_draft), do: Alternera.Editing.Kinds.RequestDraft
end
