defmodule AlterneraProxy.Editing.RenameApply do
  @moduledoc """
  The writes a save makes in the pipelines its renames reach
  (`Editing.RenamePlan`), for the items the person said Yes to in the
  save-time wizard. They go to `Editing.Session.commit/3` as its `with:`,
  so the edited pipeline and every one of them are saved in one
  transaction, or none is.

  For each item said Yes to:

    * its stored version is updated with the renamed sections, as the
      saving person, refused when it moved since the plan was built
      (`expected_updated_at`), like any stale save;
    * when its draft is to take the rename along (`carry?`), the draft row
      gets the renamed document and a log entry (`"rename_input"`,
      `"rename_inner"`, `"rename_context"`, `"rename_store"`, by the saving
      person), compare-and-set on the `rev` the plan read
      (`Draft`'s `:carry_rename`). A draft that was in step with the stored
      version moves onto the version written here, so opening it shows no
      outside change; one that was not keeps its base, and its editor has
      the decision they had anyway. Its session, if one runs, takes the row
      when it hears of the save (`Editing.Session`).

  An item with only a draft (a pipeline whose stored version passes nothing
  renamed, or one not saved yet) writes its draft alone.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Editing.RenamePlan
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline

  @typedoc "What the person chose for an item: update it, and carry the rename into its draft."
  @type choice :: %{update?: boolean(), carry?: boolean()}

  @doc "The key an item is chosen by: its pipeline id, else its draft's document id."
  @spec key(map()) :: String.t()
  def key(%{id: id}) when is_binary(id), do: id
  def key(%{draft: %{document_id: document_id}}), do: document_id

  @doc """
  The writes for `items` (`RenamePlan.plan/3`) by `choices` (`%{key =>
  choice}`; an item without one is left), as the person `actor` named `by`,
  for the changes `changes` (`RenamePlan.change/0`) of the pipeline named
  `callee`.
  """
  @spec writes([map()], %{String.t() => choice()}, String.t(), keyword()) ::
          [(-> {:ok, term()} | {:error, term()})]
  def writes(items, choices, tenant_id, opts) do
    for item <- items,
        %{update?: true} = choice <- [Map.get(choices, key(item))],
        do: fn -> write(item, choice, tenant_id, opts) end
  end

  # The stored write's changeset defers its announcement
  # (`Pipelines.in_transaction_context/0`); the write answers with it, for
  # the session to run once the transaction committed.
  @doc """
  A save's `info` (`Session.commit/3`) without the warnings its checks gave
  about a pipeline among `items` the same save updated (`choices`): they ran
  on the edited pipeline before the others were written, and say a caller
  passes an old input name (`changes`) or an endpoint does not fill a
  renamed inner parameter, which they no longer do.
  """
  @spec settled(map(), [map()], %{String.t() => choice()}, [RenamePlan.change()]) :: map()
  def settled(info, items, choices, changes) do
    phrases =
      for change <- changes, phrase = stale_phrase(change), phrase != nil, do: phrase

    updated =
      for item <- items,
          item.id,
          match?(%{update?: true}, Map.get(choices, key(item))),
          do: item.id

    Map.update(info, :warnings, [], fn warnings ->
      Enum.reject(warnings, fn warning ->
        Enum.any?(updated, &String.contains?(warning, &1)) and
          Enum.any?(phrases, &String.contains?(warning, &1))
      end)
    end)
  end

  defp stale_phrase({:input, old, _new}), do: "passes #{old}"
  defp stale_phrase({:inner, _old, new}), do: "does not fill inner parameter #{new}"
  defp stale_phrase({_kind, _old, _new}), do: nil

  @doc """
  `writes/4` for `changes` of `edited` (the pipeline being saved), as
  `actor`: the log entries name them, by the name the actor goes by in the
  editing session.
  """
  @spec rename_writes(
          [map()],
          %{String.t() => choice()},
          map(),
          [RenamePlan.change()],
          term()
        ) ::
          [(-> {:ok, term()} | {:error, term()})]
  def rename_writes(items, choices, edited, changes, actor) do
    writes(items, choices, edited.tenant_id,
      actor: actor,
      by: Session.display_name(actor),
      callee: edited.name,
      changes: changes,
      context: %{refactoring: true}
    )
  end

  defp write(item, choice, tenant_id, opts) do
    with {:ok, stored} <- update_stored(item, tenant_id, opts),
         {:ok, _draft} <- carry(item, choice, stored, tenant_id, opts) do
      {:ok, announcement(stored, opts)}
    end
  end

  defp announcement(nil, _opts), do: fn -> :ok end

  defp announcement({updated, _version_id, changeset}, opts),
    do: fn -> Pipelines.announce_committed(changeset, updated, Keyword.fetch!(opts, :actor)) end

  defp update_stored(%{stored: nil}, _tenant_id, _opts), do: {:ok, nil}

  defp update_stored(
         %{id: id, stored: %{renamed: renamed}, updated_at: updated_at},
         tenant_id,
         opts
       ) do
    actor = Keyword.fetch!(opts, :actor)

    with {:ok, pipeline} <- Ash.get(Pipeline, id, actor: actor, tenant: tenant_id),
         changeset =
           Ash.Changeset.for_update(
             pipeline,
             :update,
             Map.put(renamed, :expected_updated_at, updated_at),
             actor: actor,
             context:
               Map.merge(Keyword.get(opts, :context, %{}), Pipelines.in_transaction_context())
           ),
         {:ok, updated} <- Ash.update(changeset) do
      {:ok, {updated, version_id(updated, tenant_id), changeset}}
    else
      {:error, error} ->
        Logger.warning("Rename: pipeline #{id} not updated: #{inspect(error)}")
        {:error, {:pipeline, id, error}}
    end
  end

  defp carry(%{draft: nil}, _choice, _stored, _tenant_id, _opts), do: {:ok, nil}
  defp carry(_item, %{carry?: false}, _stored, _tenant_id, _opts), do: {:ok, nil}

  defp carry(%{draft: draft} = item, _choice, stored, tenant_id, opts) do
    key = Sessions.key(tenant_id, :pipeline, draft.document_id)
    actor = Keyword.fetch!(opts, :actor)

    with :ok <- may_write(draft.document_id, tenant_id, actor) do
      carry_row(Sessions.draft(key), item, stored, tenant_id, opts)
    end
  end

  # The draft is written as the system, as a session writes its own row;
  # the person saving must be one who may write the pipeline it drafts (a
  # draft of a pipeline not yet created: one who may create it), as the
  # stored write checks for itself.
  defp may_write("new:" <> _ = document_id, tenant_id, actor) do
    Pipeline
    |> Ash.Changeset.new()
    |> Ash.Changeset.force_change_attribute(:tenant_id, tenant_id)
    |> Ash.Changeset.for_create(:create, %{}, actor: actor, tenant: tenant_id)
    |> Ash.can(actor, tenant: tenant_id, maybe_is: false)
    |> permitted(document_id)
  end

  defp may_write(document_id, tenant_id, actor) do
    case Ash.get(Pipeline, document_id, authorize?: false, tenant: tenant_id) do
      {:ok, pipeline} ->
        {pipeline, :update}
        |> Ash.can(actor, tenant: tenant_id, maybe_is: false)
        |> permitted(document_id)

      {:error, error} ->
        Logger.warning("Rename: pipeline #{document_id} of a draft not read: #{inspect(error)}")
        {:error, {:draft, document_id, error}}
    end
  end

  defp permitted({:ok, true}, _document_id), do: :ok
  defp permitted({:ok, true, _subject}, _document_id), do: :ok
  defp permitted({:ok, true, _changeset, _query}, _document_id), do: :ok

  defp permitted({:ok, false_or_maybe}, document_id) when false_or_maybe in [false, :maybe],
    do: forbidden(document_id)

  defp permitted({:ok, false, _error}, document_id), do: forbidden(document_id)

  defp permitted({:error, error}, document_id) do
    Logger.warning("Rename: draft #{document_id} not authorized: #{inspect(error)}")
    {:error, {:draft, document_id, error}}
  end

  defp forbidden(document_id) do
    Logger.warning("Rename: draft #{document_id} not carried: the actor may not write it")
    {:error, {:draft, document_id, :forbidden}}
  end

  defp carry_row(read, item, stored, tenant_id, opts) do
    draft = item.draft

    case read do
      {:ok, %Draft{} = row} ->
        row
        |> Ash.Changeset.for_update(:carry_rename, carry_args(row, item, stored, opts))
        |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)
        |> case do
          {:ok, row} ->
            {:ok, row}

          {:error, error} ->
            Logger.warning("Rename: draft #{draft.document_id} not carried: #{inspect(error)}")
            {:error, {:draft, draft.document_id, error}}
        end

      {:ok, nil} ->
        Logger.warning("Rename: draft #{draft.document_id} is gone")
        {:error, {:draft, draft.document_id, :gone}}

      {:error, error} ->
        Logger.warning("Rename: draft #{draft.document_id} not read: #{inspect(error)}")
        {:error, {:draft, draft.document_id, error}}
    end
  end

  defp carry_args(row, item, stored, opts) do
    {updated_at, version_id, move?} =
      case stored do
        {updated, version_id, _changeset} -> {updated.updated_at, version_id, in_step?(row, item)}
        nil -> {nil, nil, false}
      end

    %{
      base_rev: item.draft.rev,
      document: item.draft.document,
      base_updated_at: updated_at,
      base_version_id: version_id,
      move_base?: move?,
      entry: entry(item, opts)
    }
  end

  # The draft's log entry: `rename_input`, `rename_inner`,
  # `rename_context` or `rename_store` for the one kind the draft uses
  # (`rename` for more),
  # naming the names of that kind.
  defp entry(item, opts) do
    kinds = item.draft.sites |> Enum.map(& &1.kind) |> Enum.uniq()
    changes = Keyword.get(opts, :changes, [])
    shown = Enum.filter(changes, fn {kind, _old, _new} -> kind in kinds end)
    shown = if shown == [], do: changes, else: shown

    type =
      case kinds do
        [kind] when kind in [:input, :inner, :context, :store] -> "rename_#{kind}"
        _more -> "rename"
      end

    %{
      "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "by" => Keyword.get(opts, :by),
      "client_kind" => "refactoring",
      "type" => type,
      "target" => Keyword.get(opts, :callee),
      "name" => Enum.map_join(shown, ", ", &elem(&1, 1)),
      "to" => Enum.map_join(shown, ", ", &elem(&1, 2))
    }
  end

  defp in_step?(%{base_updated_at: %DateTime{} = base}, %{updated_at: %DateTime{} = read}),
    do: DateTime.compare(base, read) == :eq

  defp in_step?(_row, _item), do: false

  defp version_id(updated, tenant_id) do
    Pipeline.Version
    |> Ash.Query.filter(version_source_id == ^updated.id)
    |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, [version]} ->
        version.id

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error("Rename: versions of pipeline #{updated.id} not read: #{inspect(error)}")
        nil
    end
  end
end
