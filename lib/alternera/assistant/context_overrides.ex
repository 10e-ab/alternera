defmodule Alternera.Assistant.ContextOverrides do
  @moduledoc """
  What the assistant gives a model to read, as a tenant edited it
  (`Assistant.ContextOverride`), and the one place the shipped text of a
  part is swapped for the tenant's.

  Every reader of a shipped text asks here with the shipped text in hand:
  `text/3` answers the tenant's override when one exists, stale or not,
  and the shipped text otherwise. The readers are `system_prompt/2`
  (`PageContext.api_system_prompt/1`'s guidance, on both API backends and
  the CLI), `Mcp.PipelineGuide.guide/3` (the core and each topic) and the
  MCP endpoint's `tools/list` with `Mcp.ContextReport`
  (`tool_description/3`: a tool's description, which every MCP client of
  the tenant sees, the hosted assistant, an external client and a local
  model alike). An override is a per-tenant constant: the prefix a
  provider caches stays the same from turn to turn.

  The parts and their budgets (`Assistant.ContextBudget`; an override
  counts against the budget of the part it replaces, enforced at save):
  `system_prompt` (`system_prompt`), `guide:core` (`guide_core`),
  `guide:<topic>` (`guide_topic`), `tool:<name>` (`largest_tool`, the
  whole definition's budget, so a description cannot pass it alone) and
  `migrate:<slug>`, a shipped or plugin migration guide
  (`migration_guide`).

  **Stale.** Each row keeps the SHA-256 of the shipped text it was written
  against (`hash/1`). A release that changes the shipped text leaves the
  hashes different (`status/3` answers `:stale`); the override still
  stands until the admin restores (the row goes) or keeps (`keep/4`, the
  new hash). Nothing here is safety: what the assistant may do is
  enforced in the tools (`Assistant.ToolScope`, the cards), never in the
  prompt, so an edited prompt widens nothing.

  **Off.** A tenant may also turn items off (`Assistant.ContextSwitch`,
  `disable/3`, `enable/3`): a tool, a page's area of tools, a guide topic,
  the conventions line, a recipe. Each reader asks `disabled/1` or
  `enabled?/2` and leaves a turned-off item out (the MCP endpoint's tool
  allowlist, `Assistant.Turn.ToolProfile`'s area, `Mcp.PipelineGuide`,
  the notes, and `Pipelines.RecipeIndex` through `Pipelines.Hooks`).

  **Added.** A tenant's own guide topics (`Assistant.GuideTopic`, read by
  `Assistant.MigrationGuides`) are kept with them: `guide_topics/1`; so
  are its notes per plugin (`Assistant.PluginNote`, `plugin_notes/1`),
  which add to a plugin's topic where an override replaces it
  (`Assistant.PluginNotes`).

  The tenant's rows of the four kinds are one entry of the settings cache
  (`SettingsCache.get_context_overrides/1`), the overrides by part, the
  set of items turned off, the guide topics and the plugin notes by plugin
  id, filled on a miss, dropped by a write on this node and by
  the cache's full refresh, which is how another node of a cluster sees a
  change within `Settings.Defaults.settings_refresh_ms/0`.
  """

  require Logger
  require Ash.Query

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverride
  alias Alternera.Assistant.ContextOverride.Part
  alias Alternera.Assistant.ContextSwitch
  alias Alternera.Assistant.ContextSwitch.Item
  alias Alternera.Assistant.GuideTopic
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.PluginNote
  alias Alternera.Assistant.PluginNotes
  alias Alternera.Assistant.RenamedTools
  alias Alternera.SettingsCache
  alias Alternera.SystemActor

  @type override :: %{text: String.t(), shipped_hash: String.t(), updated_at: DateTime.t()}
  @type status :: :shipped | :modified | :stale

  @system_prompt "system_prompt"
  @guide_core "guide:core"

  @doc "The pattern a part's key matches."
  @spec part_pattern() :: Regex.t()
  defdelegate part_pattern, to: Part, as: :pattern

  @doc "The part key of the system prompt."
  @spec system_prompt_part() :: String.t()
  def system_prompt_part, do: @system_prompt

  @doc "The part key of a tool's description."
  @spec tool_part(String.t()) :: String.t()
  def tool_part(name), do: "tool:" <> name

  @doc "Whether `part` is a key an override may have (`part_pattern/0`)."
  @spec part?(term()) :: boolean()
  defdelegate part?(part), to: Part, as: :valid?

  @doc """
  The budget (`Assistant.ContextBudget`) an override of `part` counts
  against, by name, or nil for a key that is no part.
  """
  @spec budget(String.t()) :: atom() | nil
  def budget(@system_prompt), do: :system_prompt
  def budget(@guide_core), do: :guide_core
  def budget("guide:" <> _topic), do: :guide_topic
  def budget("tool:" <> _name), do: :largest_tool
  def budget("migrate:" <> _slug), do: :migration_guide
  def budget(_part), do: nil

  @doc "The most bytes an override of `part` may hold: its budget's size."
  @spec max_bytes(String.t()) :: pos_integer() | nil
  def max_bytes(part) do
    case budget(part) do
      nil -> nil
      name -> ContextBudget.get(name)
    end
  end

  @doc """
  `max_bytes/1` in a tenant: a plugin's topic (`guide:<plugin id>`) shares
  its budget with the tenant's note for the plugin, so an override of it
  may hold the budget less the note's block (`PluginNotes.block/1`).
  """
  @spec max_bytes(String.t(), String.t() | nil) :: pos_integer() | nil
  def max_bytes("guide:" <> slug = part, tenant_id) when is_binary(tenant_id) do
    case {max_bytes(part), plugin_note(tenant_id, slug)} do
      {nil, _note} -> nil
      {max, nil} -> max
      {max, note} -> max(max - byte_size(PluginNotes.block(note)), 0)
    end
  end

  def max_bytes(part, _tenant_id), do: max_bytes(part)

  @doc "The SHA-256 of a shipped text, hex, as a row keeps it."
  @spec hash(String.t()) :: String.t()
  def hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  ## Reading

  @doc """
  The tenant's overrides by part: from the settings cache, or read and
  cached on a miss (`cached/1`). A read that fails is logged and gives
  none, so the model gets the shipped texts.
  """
  @spec for_tenant(String.t() | nil) :: %{String.t() => override()}
  def for_tenant(tenant_id), do: cached(tenant_id).overrides

  @doc """
  The items the tenant turned off (`Assistant.ContextSwitch`), as a set of
  keys: `area:<area>`, `guide:<topic>`, `conventions`, `tool:<name>`,
  `recipe:<slug>`. Empty without a tenant, and when the read fails (logged):
  every item is on then.
  """
  @spec disabled(String.t() | nil) :: MapSet.t(String.t())
  def disabled(tenant_id), do: cached(tenant_id).disabled

  @doc """
  The tenant's own guide topics (`Assistant.GuideTopic`), on and off, by
  title. None without a tenant, and when the read fails (logged).
  """
  @spec guide_topics(String.t() | nil) :: [GuideTopic.t()]
  def guide_topics(tenant_id), do: cached(tenant_id).guides

  @doc """
  The tenant's notes per plugin (`Assistant.PluginNote`), the text by
  plugin id, plugins not installed here included. None without a tenant,
  and when the read fails (logged).
  """
  @spec plugin_notes(String.t() | nil) :: %{String.t() => String.t()}
  def plugin_notes(tenant_id), do: cached(tenant_id).notes

  @doc "The tenant's note for `plugin_id`, or nil."
  @spec plugin_note(String.t() | nil, String.t()) :: String.t() | nil
  def plugin_note(tenant_id, plugin_id), do: Map.get(plugin_notes(tenant_id), plugin_id)

  @doc "Whether the tenant has `item` on: true unless it turned it off."
  @spec enabled?(String.t() | nil, String.t()) :: boolean()
  def enabled?(tenant_id, item), do: not MapSet.member?(disabled(tenant_id), item)

  @doc """
  The rest of each turned-off key that starts with `prefix`: the names of
  the tools turned off for `"tool:"`, the recipe slugs for `"recipe:"`.
  """
  @spec disabled_names(String.t() | nil, String.t()) :: MapSet.t(String.t())
  def disabled_names(tenant_id, prefix) do
    for "" <> item <- disabled(tenant_id),
        String.starts_with?(item, prefix),
        into: MapSet.new(),
        do: String.replace_prefix(item, prefix, "")
  end

  # Both kinds of row are one entry of the settings cache, filled by one
  # read and dropped by a write of either.
  defp cached(nil), do: %{overrides: %{}, disabled: MapSet.new(), guides: [], notes: %{}}

  defp cached(tenant_id) do
    case SettingsCache.get_context_overrides(tenant_id) do
      {:ok, cached} ->
        cached

      :miss ->
        # Taken before the read, so a write that lands during it keeps
        # this read's rows out of the cache (`SettingsCache.put_context_overrides/3`).
        generation = SettingsCache.context_overrides_generation(tenant_id)

        case {read(tenant_id), read_switches(tenant_id), read_guides(tenant_id),
              read_notes(tenant_id)} do
          {{:ok, rows}, {:ok, switches}, {:ok, guides}, {:ok, notes}} ->
            cached = %{
              overrides:
                rows
                |> former_first(& &1.part)
                |> Map.new(fn row ->
                  {RenamedTools.current_key(row.part),
                   %{text: row.text, shipped_hash: row.shipped_hash, updated_at: row.updated_at}}
                end),
              disabled: MapSet.new(switches, &RenamedTools.current_key(&1.item)),
              guides: guides,
              notes: Map.new(notes, &{&1.plugin_id, &1.text})
            }

            SettingsCache.put_context_overrides(tenant_id, cached, generation)
            cached

          {overrides, switches, guides, notes} ->
            Logger.error(
              "Could not read the assistant context overrides, switches, guide topics and " <>
                "plugin notes of tenant #{tenant_id}; the shipped texts are used, every item " <>
                "is on and the tenant's own guide topics and notes are left out: " <>
                inspect(Enum.reject([overrides, switches, guides, notes], &match?({:ok, _}, &1)))
            )

            %{overrides: %{}, disabled: MapSet.new(), guides: [], notes: %{}}
        end
    end
  end

  # Rows under a tool's old name before those under its own, which win.
  defp former_first(rows, key),
    do: Enum.sort_by(rows, &(RenamedTools.current_key(key.(&1)) == key.(&1)))

  @doc "The tenant's override of `part`, or nil."
  @spec get(String.t() | nil, String.t()) :: override() | nil
  def get(tenant_id, part), do: Map.get(for_tenant(tenant_id), part)

  @doc "`shipped` as the tenant edited it: the override's text when there is one."
  @spec text(String.t() | nil, String.t(), String.t()) :: String.t()
  def text(tenant_id, part, shipped) do
    case get(tenant_id, part) do
      nil -> shipped
      %{text: text} -> text
    end
  end

  @doc """
  Whether the tenant reads `part` as shipped, as modified, or as modified
  while the shipped text changed since (`:stale`).
  """
  @spec status(String.t() | nil, String.t(), String.t()) :: status()
  def status(tenant_id, part, shipped) do
    case get(tenant_id, part) do
      nil -> :shipped
      %{shipped_hash: hash} -> if hash == hash(shipped), do: :modified, else: :stale
    end
  end

  @doc """
  The system prompt of a conversation in `tenant_id`
  (`PageContext.api_system_prompt/1` with `opts`): the tenant's text, a
  template filled with the user's name and the tenant's data-access line
  (`PageContext.fill_template/2`), with the notes block after it as on the
  shipped one.
  """
  @spec system_prompt(String.t() | nil, keyword()) :: String.t()
  def system_prompt(tenant_id, opts) do
    case get(tenant_id, @system_prompt) do
      nil ->
        PageContext.api_system_prompt(opts)

      %{text: template} ->
        PageContext.fill_template(template, opts) <> PageContext.notes_block(opts[:notes])
    end
  end

  @doc "A tool's description as the tenant edited it (`tool:<name>`)."
  @spec tool_description(String.t() | nil, String.t(), String.t()) :: String.t()
  def tool_description(tenant_id, name, shipped), do: text(tenant_id, tool_part(name), shipped)

  @doc """
  `tools`, the MCP `tools/list` answer's definitions (string keys, `"name"`
  and `"description"`), with each description as the tenant edited it.
  Without overrides the list comes back as it is.
  """
  @spec apply_to_tools(String.t() | nil, [map()]) :: [map()]
  def apply_to_tools(tenant_id, tools) when is_list(tools) do
    case for_tenant(tenant_id) do
      overrides when map_size(overrides) == 0 ->
        tools

      overrides ->
        Enum.map(tools, fn
          %{"name" => name} = tool when is_binary(name) ->
            case Map.get(overrides, tool_part(name)) do
              nil -> tool
              %{text: text} -> Map.put(tool, "description", text)
            end

          tool ->
            tool
        end)
    end
  end

  ## Writing

  @doc """
  Saves `text` as the tenant's `part`, written against `shipped` (whose
  hash the row keeps), acting as `actor`. Refused over the part's budget,
  for a key that is no part, and for a conversation key.
  """
  @spec put(String.t(), String.t(), String.t(), String.t(), term()) ::
          {:ok, ContextOverride.t()} | {:error, term()}
  def put(tenant_id, part, text, shipped, actor) do
    ContextOverride.put(
      %{tenant_id: tenant_id, part: part, text: text, shipped_hash: hash(shipped)},
      actor: actor,
      tenant: tenant_id
    )
  end

  @doc """
  Keeps the tenant's `part` after the shipped text changed: records the
  hash of the shipped text as it is now. `{:error, :not_overridden}`
  without a row.
  """
  @spec keep(String.t(), String.t(), String.t(), term()) ::
          {:ok, ContextOverride.t()} | {:error, term()}
  def keep(tenant_id, part, shipped, actor) do
    case rows(tenant_id, part, actor) do
      {:ok, []} ->
        {:error, :not_overridden}

      {:ok, rows} ->
        ContextOverride.keep(List.last(rows), %{shipped_hash: hash(shipped)}, actor: actor)

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Restores the shipped text of `part`: deletes the row, nothing else.
  `:ok` without a row too.
  """
  @spec restore(String.t(), String.t(), term()) :: :ok | {:error, term()}
  def restore(tenant_id, part, actor) do
    with {:ok, rows} <- rows(tenant_id, part, actor),
         do: each_row(rows, &ContextOverride.restore(&1, actor: actor))
  end

  @doc """
  Restores every part of the tenant: `{:ok, how_many}`, in one
  transaction, so a refusal restores none.
  """
  @spec restore_all(String.t(), term()) :: {:ok, non_neg_integer()} | {:error, term()}
  def restore_all(tenant_id, actor) do
    with {:ok, rows} <- ContextOverride.list(actor: actor, tenant: tenant_id) do
      Alternera.Repo.transaction(fn ->
        Enum.reduce(rows, 0, fn row, count ->
          case ContextOverride.restore(row, actor: actor) do
            :ok -> count + 1
            {:error, error} -> Alternera.Repo.rollback(error)
          end
        end)
      end)
    end
  end

  @doc """
  Turns `item` off for the tenant (`Assistant.ContextSwitch`), acting as
  `actor`. Refused for a key that is no item and for a conversation key.
  """
  @spec disable(String.t(), String.t(), term()) :: {:ok, ContextSwitch.t()} | {:error, term()}
  def disable(tenant_id, item, actor) do
    ContextSwitch.disable(%{tenant_id: tenant_id, item: item}, actor: actor, tenant: tenant_id)
  end

  @doc """
  Turns `item` back on: deletes its row. `:ok` without a row too, and when
  another request deleted the row between this one's read and its delete.
  """
  @spec enable(String.t(), String.t(), term()) :: :ok | {:error, term()}
  def enable(tenant_id, item, actor) do
    with {:ok, rows} <- find_switches(tenant_id, RenamedTools.keys(item), actor),
         do: each_row(rows, &destroy_switch(&1, tenant_id, &1.item, actor))
  end

  defp find_switches(tenant_id, items, actor) do
    ContextSwitch
    |> Ash.Query.filter(item in ^items)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp each_row(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # A row deleted under this request fails the destroy's policy filter (it
  # matches no row), which reads as Forbidden; the item is on all the same.
  @doc false
  def destroy_switch(row, tenant_id, item, actor) do
    case ContextSwitch.enable(row, actor: actor) do
      :ok ->
        :ok

      {:error, error} ->
        if match?({:ok, []}, find_switches(tenant_id, [item], actor)) do
          Logger.warning(
            "#{item} of tenant #{tenant_id} was turned back on by another request first; " <>
              "this one's delete failed with #{inspect(error)}"
          )

          :ok
        else
          {:error, error}
        end
    end
  end

  @doc """
  Every override of the tenant, read without authorization: for an export
  and the import's preview. A read that fails is logged and returned.
  """
  @spec list(String.t()) :: {:ok, [ContextOverride.t()]} | {:error, term()}
  def list(tenant_id) do
    case read(tenant_id) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Could not read the assistant context overrides of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Writes the overrides of an import, each `%{"part" => _, "text" => _,
  "shipped_hash" => _}`, as `actor`: `{:ok, written}`, or the first
  refusal as `{:error, part, error}` with nothing written: the rows go
  in one transaction, rolled back on a refusal. The hash travels as it
  was, so a part whose shipped text differs here shows as stale.
  """
  @spec import(String.t(), [map()], term()) ::
          {:ok, non_neg_integer()} | {:error, String.t(), term()}
  def import(tenant_id, overrides, actor) do
    Alternera.Repo.transaction(fn ->
      overrides
      |> former_first(&imported_part/1)
      |> Enum.reduce(0, fn
        %{"part" => part, "text" => text, "shipped_hash" => hash}, count ->
          case ContextOverride.put(
                 %{
                   tenant_id: tenant_id,
                   part: RenamedTools.current_key(part),
                   text: text,
                   shipped_hash: hash
                 },
                 actor: actor,
                 tenant: tenant_id
               ) do
            {:ok, _row} -> count + 1
            {:error, error} -> Alternera.Repo.rollback({part_name(part), error})
          end

        other, _count ->
          Alternera.Repo.rollback(
            {inspect(other), "an override is a part, a text and a shipped_hash"}
          )
      end)
    end)
    |> case do
      {:ok, count} ->
        # Each row's after-transaction hook drops the cache once the
        # transaction commits; dropped here as well, so a caller need not
        # rely on the hook's timing.
        refresh(tenant_id)
        {:ok, count}

      {:error, {part, error}} ->
        {:error, part, error}
    end
  end

  @doc """
  Every item the tenant turned off, read without authorization: for an
  export and the import's preview. A read that fails is logged and
  returned.
  """
  @spec list_switches(String.t()) :: {:ok, [ContextSwitch.t()]} | {:error, term()}
  def list_switches(tenant_id) do
    case read_switches(tenant_id) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Could not read the assistant context switches of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Makes `off`, an import's list of item keys, the tenant's set of items
  turned off, as `actor`: the items in it and not off here are turned
  off, the items off here and not in it are turned back on. `{:ok,
  %{off: turned_off, on: turned_on}}`, or the first refusal as `{:error,
  item, error}` with nothing written: every key is checked first
  (`ContextSwitch.Item`), and the rows go in one transaction, rolled back
  on a refusal.
  """
  @spec import_switches(String.t(), [term()], term()) ::
          {:ok, %{off: non_neg_integer(), on: non_neg_integer()}}
          | {:error, String.t(), term()}
  def import_switches(tenant_id, off, actor) do
    case Enum.reject(off, &Item.valid?/1) do
      [bad | _] ->
        {:error, part_name(bad), Item.refusal()}

      [] ->
        do_import_switches(tenant_id, MapSet.new(off, &RenamedTools.current_key/1), actor)
    end
  end

  defp do_import_switches(tenant_id, off, actor) do
    Alternera.Repo.transaction(fn ->
      rows =
        case ContextSwitch.list(actor: actor, tenant: tenant_id) do
          {:ok, rows} -> rows
          {:error, error} -> Alternera.Repo.rollback({"the switches here", error})
        end

      here = MapSet.new(rows, & &1.item)

      turned_off =
        off
        |> MapSet.difference(here)
        |> Enum.sort()
        |> Enum.reduce(0, fn item, count ->
          case disable(tenant_id, item, actor) do
            {:ok, _row} -> count + 1
            {:error, error} -> Alternera.Repo.rollback({item, error})
          end
        end)

      turned_on =
        rows
        |> Enum.reject(&MapSet.member?(off, &1.item))
        |> Enum.reduce(0, fn row, count ->
          case ContextSwitch.enable(row, actor: actor) do
            :ok -> count + 1
            {:error, error} -> Alternera.Repo.rollback({row.item, error})
          end
        end)

      %{off: turned_off, on: turned_on}
    end)
    |> case do
      {:ok, counts} ->
        # As in `import/3`: dropped here as well as by each row's hook.
        refresh(tenant_id)
        {:ok, counts}

      {:error, {item, error}} ->
        Logger.error(
          "Failed to import the assistant context switches of tenant #{tenant_id} " <>
            "at #{item}: #{inspect(error)}"
        )

        {:error, item, error}
    end
  end

  defp imported_part(%{"part" => part}), do: part
  defp imported_part(_other), do: nil

  # A part key from a file may be anything; it is named, never raised on.
  defp part_name(part) when is_binary(part), do: part
  defp part_name(part), do: inspect(part)

  @doc "Drops the tenant's cached overrides on this node; the next read loads them again."
  @spec refresh(String.t() | nil) :: :ok
  def refresh(nil), do: :ok
  def refresh(tenant_id), do: SettingsCache.drop_context_overrides(tenant_id)

  # The rows of `part`, one under a tool's old name first.
  defp rows(tenant_id, part, actor) do
    parts = RenamedTools.keys(part)

    ContextOverride
    |> Ash.Query.filter(part in ^parts)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, rows} -> {:ok, former_first(rows, & &1.part)}
      {:error, error} -> {:error, error}
    end
  end

  defp read_switches(tenant_id) do
    ContextSwitch
    |> Ash.Query.sort(item: :asc)
    |> Ash.read(tenant: tenant_id, actor: SystemActor.new(), authorize?: false)
  end

  defp read_guides(tenant_id) do
    GuideTopic
    |> Ash.Query.sort(title: :asc)
    |> Ash.read(tenant: tenant_id, actor: SystemActor.new(), authorize?: false)
  end

  defp read_notes(tenant_id) do
    PluginNote
    |> Ash.Query.sort(plugin_id: :asc)
    |> Ash.read(tenant: tenant_id, actor: SystemActor.new(), authorize?: false)
  end

  defp read(tenant_id) do
    ContextOverride
    |> Ash.Query.sort(part: :asc)
    |> Ash.read(tenant: tenant_id, actor: SystemActor.new(), authorize?: false)
  end
end
