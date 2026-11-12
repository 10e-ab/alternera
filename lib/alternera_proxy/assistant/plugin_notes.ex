defmodule AlterneraProxy.Assistant.PluginNotes do
  @moduledoc """
  What a tenant tells the assistant about a plugin (`Assistant.PluginNote`):
  read from the settings-cache entry the context overrides share
  (`ContextOverrides.plugin_notes/1`), written here.

  A note **adds** to the plugin's guide topic where an override
  (`ContextOverrides`, part `guide:<plugin id>`) replaces it:
  `Mcp.PipelineGuide.guide/3` serves it after the topic as the tenant
  reads it, under the heading `block/1` puts before it, and marks the
  plugin in the core's index "(has notes for this tenant)", so the model
  knows to open the topic without paying for the note on every turn. A
  topic turned off (`Assistant.ContextSwitch`) leaves its note out with
  it.

  **Budget.** The topic and its note share the `guide_topic` budget
  (`Assistant.ContextBudget`): a note is held to the room its topic
  leaves (`Mcp.PipelineGuide.note_room/2`, passed in as `room`), and an
  override of the topic to the budget less the note's block
  (`ContextOverrides.max_bytes/2`). Both are bytes of text, as an
  override's budget is.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.PluginNote
  alias AlterneraProxy.SystemActor

  @heading "\n\n#### In this tenant\n"

  @doc """
  What a note adds to its plugin's topic: the heading and the note, or
  nothing for no note.
  """
  @spec block(String.t() | nil) :: String.t()
  def block(nil), do: ""
  def block(""), do: ""
  def block(text) when is_binary(text), do: @heading <> String.trim(text) <> "\n"

  @doc "The bytes of the heading a note is served under."
  @spec heading_bytes() :: pos_integer()
  def heading_bytes, do: byte_size(@heading) + 1

  @doc "The most bytes a note may hold with no topic text before it: the topic budget less the heading."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: ContextBudget.get(:guide_topic) - heading_bytes()

  @doc """
  The room a topic of `topic_bytes` leaves for its note in the
  `guide_topic` budget, never below zero.
  """
  @spec room(non_neg_integer()) :: non_neg_integer()
  def room(topic_bytes), do: max(max_bytes() - topic_bytes, 0)

  ## Writing

  @doc """
  Saves `text` as the tenant's note for `plugin_id`, acting as `actor`,
  held to `room` bytes (the whole budget for nil). A text of only blanks
  deletes the note.
  """
  @spec put(String.t(), String.t(), String.t(), term(), non_neg_integer() | nil) ::
          {:ok, PluginNote.t() | nil} | {:error, term()}
  def put(tenant_id, plugin_id, text, actor, room) do
    if String.trim(text) == "" do
      with :ok <- delete(tenant_id, plugin_id, actor), do: {:ok, nil}
    else
      PluginNote.put(
        %{tenant_id: tenant_id, plugin_id: plugin_id, text: text, room: room},
        actor: actor,
        tenant: tenant_id
      )
    end
  end

  @doc "Deletes the tenant's note for `plugin_id`; `:ok` without one too."
  @spec delete(String.t(), String.t(), term()) :: :ok | {:error, term()}
  def delete(tenant_id, plugin_id, actor) do
    PluginNote
    |> Ash.Query.filter(plugin_id == ^plugin_id)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, nil} -> :ok
      {:ok, row} -> PluginNote.remove(row, actor: actor)
      {:error, error} -> {:error, error}
    end
  end

  ## Reading for an export and the page

  @doc """
  Every note of the tenant, by plugin id, with the user who last saved
  it, read without authorization: for the Context page, an export and the
  import's preview. A read that fails is logged and returned.
  """
  @spec list(String.t()) :: {:ok, [PluginNote.t()]} | {:error, term()}
  def list(tenant_id) do
    PluginNote
    |> Ash.Query.sort(plugin_id: :asc)
    |> Ash.Query.load(:updated_by)
    |> Ash.read(tenant: tenant_id, actor: SystemActor.new(), authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Could not read the assistant plugin notes of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Writes the notes of an import, each `%{"plugin_id" => _, "text" => _}`,
  as `actor`, each held to `room.(plugin_id)` bytes: `{:ok, written}`,
  or the first refusal as `{:error, plugin_id, error}` with nothing
  written: the rows go in one transaction, rolled back on a refusal. The
  tenant's notes for other plugins stay.
  """
  @spec import(String.t(), [map()], term(), (String.t() -> non_neg_integer() | nil)) ::
          {:ok, non_neg_integer()} | {:error, String.t(), term()}
  def import(tenant_id, notes, actor, room) do
    AlterneraProxy.Repo.transaction(fn ->
      Enum.reduce(notes, 0, fn
        %{"plugin_id" => plugin_id, "text" => text}, count
        when is_binary(plugin_id) and is_binary(text) ->
          case PluginNote.put(
                 %{
                   tenant_id: tenant_id,
                   plugin_id: plugin_id,
                   text: text,
                   room: room.(plugin_id)
                 },
                 actor: actor,
                 tenant: tenant_id
               ) do
            {:ok, _row} -> count + 1
            {:error, error} -> AlterneraProxy.Repo.rollback({plugin_id, error})
          end

        other, _count ->
          AlterneraProxy.Repo.rollback(
            {inspect(other), "a plugin note is a plugin id and a text"}
          )
      end)
    end)
    |> case do
      {:ok, count} ->
        # Dropped here as well as by each row's hook, as `ContextOverrides.import/3` does.
        ContextOverrides.refresh(tenant_id)
        {:ok, count}

      {:error, {plugin_id, error}} ->
        Logger.error(
          "Failed to import the assistant plugin notes of tenant #{tenant_id} " <>
            "at #{plugin_id}: #{inspect(error)}"
        )

        {:error, plugin_id, error}
    end
  end
end
