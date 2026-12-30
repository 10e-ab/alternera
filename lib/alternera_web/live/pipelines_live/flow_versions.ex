defmodule AlterneraWeb.PipelinesLive.FlowVersions do
  @moduledoc """
  The switcher beside the pipeline's name in its flow: which version of the
  pipeline is open, and the others there are.

    * **Live**: what serves traffic. Without release control that is the
      pipeline as saved; with it, the released revision, opened read only
      when a later one is saved.
    * **Saved, not released**, with release control only, while the saved
      pipeline is not the released one.
    * **Draft of …**, one per open request that holds a draft of the pipeline
      (`Intakes.Drafts.for_pipeline/3`).

  Each entry is a link to its own address, so each can be shared and opened
  side by side in the Workbench. With nothing but Live to show there is no
  switcher.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.ActionsMenu, only: [actions_menu: 1]

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Releases
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState

  @type t :: %{
          revision: pos_integer(),
          released: pos_integer() | nil,
          control?: boolean(),
          serves: String.t(),
          drafts: [Drafts.entry()]
        }

  @doc """
  What the switcher of pipeline `id` offers, as `user` reads it; nil for a
  pipeline not saved yet, or one that cannot be read (logged).
  """
  @spec load(String.t(), term(), String.t()) :: t() | nil
  def load("new:" <> _uuid, _user, _tenant_id), do: nil

  def load(id, user, tenant_id) do
    query =
      Pipeline
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select([:id, :revision, :released_revision, :enabled, :private])

    with {:ok, %Pipeline{} = pipeline} <- Ash.read_one(query, actor: user, tenant: tenant_id),
         {:ok, drafts} <- Drafts.for_pipeline(to_string(id), user, tenant_id) do
      control? = Releases.control?(tenant_id)

      %{
        revision: pipeline.revision,
        released: if(control?, do: pipeline.released_revision, else: pipeline.revision),
        control?: control?,
        serves: serves(pipeline),
        drafts: drafts
      }
    else
      # Deleted, or not this user's to read: the flow says so itself.
      {:ok, nil} ->
        nil

      {:error, error} ->
        Logger.error("Pipeline flow: the versions of #{id} were not read: #{inspect(error)}")
        nil
    end
  end

  defp serves(%{enabled: false}), do: "disabled"

  defp serves(pipeline),
    do: if(Private.private?(pipeline), do: "runs when called", else: "handles traffic")

  @doc "Whether there is anything to switch between."
  @spec offered?(map()) :: boolean()
  def offered?(state), do: match?([_, _ | _], entries(state)) or FlowRequestDraft.draft?(state)

  @doc """
  The switcher's entries in order: `key`, `title`, `about`, `icon`, `current?`
  and `opts`, what `FlowComponents.flow_path/3` takes to open it.
  """
  @spec entries(map()) :: [map()]
  def entries(%{versions: %{} = versions} = state) do
    current = current(state)

    Enum.map(live(versions) ++ saved(versions) ++ drafts(versions.drafts), fn entry ->
      Map.put(entry, :current?, entry.key == current)
    end)
  end

  def entries(_state), do: []

  defp live(%{released: nil}), do: []

  defp live(%{released: released, revision: revision} = versions) do
    [
      %{
        key: "live",
        title: "Live",
        about: "version #{released} · #{versions.serves}",
        icon: "hero-bolt",
        opts: if(released == revision, do: [], else: [revision: released])
      }
    ]
  end

  defp saved(%{control?: true, released: released, revision: revision})
       when released != revision,
       do: [
         %{
           key: "saved",
           title: "Saved, not released",
           about: "version #{revision}",
           icon: "hero-archive-box",
           opts: []
         }
       ]

  defp saved(_versions), do: []

  defp drafts(entries) do
    for %{draft: draft, request: request, behind: behind} <- entries do
      %{
        key: "draft-" <> request.id,
        title: "Draft of #{request.title}",
        about: "from version #{draft.base_revision} · #{behind_words(behind)}",
        icon: "hero-pencil-square",
        opts: [request_draft: request.id]
      }
    end
  end

  @doc "How far a draft is behind its pipeline, in the switcher's words."
  @spec behind_words(non_neg_integer()) :: String.t()
  def behind_words(0), do: "up to date"
  def behind_words(n), do: "#{n} behind"

  # The entry the flow shows; an earlier revision is none of them, unless
  # it is the released one.
  defp current(%{versions: versions} = state) do
    request_id = FlowRequestDraft.request_id(state)

    cond do
      request_id -> "draft-" <> request_id
      FlowState.historical?(state) -> if(state.revision.number == versions.released, do: "live")
      versions.released == versions.revision -> "live"
      true -> "saved"
    end
  end

  # What the button says: the entry shown, else what is.
  defp shown(state, entries) do
    cond do
      entry = Enum.find(entries, & &1.current?) -> entry.title
      entry = FlowRequestDraft.of(state) -> "Draft of #{entry.request.title}"
      FlowState.historical?(state) -> "Version #{state.revision.number}"
      true -> "Saved"
    end
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true

  attr :workbench?, :boolean,
    default: false,
    doc: "an entry opens as a Workbench tab beside this one, not in its place"

  def switcher(assigns) do
    entries = entries(assigns.state)

    assigns =
      assign(assigns,
        entries: entries,
        shown: shown(assigns.state, entries),
        draft?: FlowRequestDraft.draft?(assigns.state),
        pipeline_id: to_string(assigns.state.pipeline.id)
      )

    ~H"""
    <.actions_menu
      :if={offered?(@state)}
      id={"#{@id}-versions"}
      menu_id={"#{@id}-versions-menu"}
      palette_scope="Version"
      class={["relative", if(@workbench?, do: "min-w-0", else: "shrink-0")]}
      width="left-0 right-auto w-80 max-w-[90vw]"
      trigger_class="alternera-btn alternera-btn-outline alternera-btn-xs max-w-full"
    >
      <:trigger>
        <span class="sr-only">Version shown: </span>
        <span
          id={"#{@id}-versions-shown"}
          class={[
            "alternera-pill alternera-bar-short truncate",
            if(@draft?, do: "alternera-pill-amber", else: "alternera-pill-gray")
          ]}
          title={@shown}
        >{@shown}</span>
        <.icon name="hero-chevron-down" class="ml-1 h-3.5 w-3.5 shrink-0" />
      </:trigger>
      <:group>
        <.link
          :for={entry <- @entries}
          id={"#{@id}-version-#{entry.key}"}
          navigate={FlowComponents.flow_path(@pipeline_id, nil, entry.opts)}
          data-workbench-open={
            @workbench? && FlowComponents.workbench_key(@pipeline_id, nil, entry.opts)
          }
          aria-current={entry.current? && "true"}
          class="alternera-menu-item"
        >
          <.icon name={entry.icon} class="mr-2 h-4 w-4 shrink-0" />
          <span class="min-w-0 flex-1">
            <span class="block truncate font-medium" title={entry.title}>{entry.title}</span>
            <span class="block text-xs text-gray-500 dark:text-gray-300">{entry.about}</span>
          </span>
          <.icon :if={entry.current?} name="hero-check" class="ml-2 h-4 w-4 shrink-0" />
        </.link>
      </:group>
    </.actions_menu>
    """
  end
end
