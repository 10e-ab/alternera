defmodule AlterneraWeb.Workbench.ReleaseCompareItem do
  @moduledoc """
  Two sets of a tenant's pipelines compared, as a Workbench item
  (`AlterneraWeb.Workbench.Item`), keyed
  `"release-compare:<from>..<to>"`, each side `live` (what everyone gets
  now), `saved` (what is stored), `pick:<id>,<id>…` (what releasing just
  those pipelines would serve) or a release's id. The Releases tab's
  Compare buttons open it (`workbench_key/2`): a ready release against what is live
  is what its Activate changes, what is live against an earlier release
  what a Roll back to it does.

  `load/2` reads both sides as `Pipelines.Releases.served/2` serves them,
  as the tab's user, who must be able to read the tenant's releases, and
  compares them (`PipelinesLive.ReleaseCompare`): counts, what runs on
  each host before and after, then a card per pipeline that differs, which
  opens to its steps, settings and match, its text diff on demand
  (`FlowHistory.text_diff/2`), and Open on canvas, the pipeline's flow tab
  on History comparing the two revisions. Beside them, the schemas and API
  definitions whose pinned revision differs between the sides
  (`PipelinesLive.ReleaseContracts`), each with its text diff on demand.
  Between the hosts and the pipelines, the alert rules in Live that watch
  something that differs between the sides (`Alerts.ReleaseCheck`), for
  information: a rule is not part of a release. A changed or removed step
  that rules watch says how many.
  The sides are read once; the tab's state keeps which cards are open and
  the text diffs read.

  Choosing other sides opens another tab, so each comparison is a tab of
  its own and Back goes to the one before.

  When the side compared to is a ready release, a user who may write
  pipelines changes what it holds from here, and the comparison is read
  again: ticked cards taken out, a card's revision chosen among the saves
  since what is live (`Releases.change_selection/4`), or single changes of
  a card taken out (`Releases.leave_out/5`, a new save without them).
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  import AlterneraWeb.NotificationHelpers

  alias Alternera.Alerts.ReleaseCheck
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.VariableManifest
  alias AlterneraWeb.Components.VariableManifestForm
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.ReleaseCompare
  alias AlterneraWeb.PipelinesLive.ReleaseCompareView
  alias AlterneraWeb.PipelinesLive.ReleaseContracts
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench

  @log "Workbench.ReleaseCompareItem"

  @doc ~s(The tab's key comparing `from` with `to`: `"live"`, `"saved"`, `pick_side/1` or a release's id.)
  @spec workbench_key(String.t(), String.t()) :: String.t()
  def workbench_key(from, to), do: "release-compare:#{from}..#{to}"

  @doc "The side that serves what releasing just the pipelines `ids` would."
  @spec pick_side(Enumerable.t()) :: String.t()
  def pick_side(ids),
    do: "pick:" <> (ids |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(","))

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "release-compare"

  @impl AlterneraWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _from, _to}, parse_id(id))

  defp parse_id(id) do
    with [from, to] <- String.split(id, "..", parts: 2),
         true <- side?(from) and side?(to) and from != to do
      {:ok, from, to}
    else
      _invalid -> :error
    end
  end

  defp side?(side) when side in ["live", "saved"], do: true
  defp side?("pick:" <> ids), do: match?({:ok, _ids}, pick_ids(ids))
  defp side?(side), do: match?({:ok, _uuid}, Ecto.UUID.cast(side))

  @impl AlterneraWeb.Workbench.Item
  def path(id) do
    {:ok, from, to} = parse_id(id)
    {"/pipelines/releases/compare", from: from, to: to}
  end

  @impl AlterneraWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    with {:ok, from, to} <- parse_id(id),
         {:ok, releases} <- read_releases(tenant_id, user),
         {:ok, from_side} <- side(from, releases),
         {:ok, to_side} <- side(to, releases),
         {:ok, old, old_unreadable} <- serve(tenant_id, from_side),
         {:ok, new, new_unreadable} <- serve(tenant_id, to_side) do
      current = current_id(releases)

      {:ok,
       %{
         from: from,
         to: to,
         from_label: label(from_side, current),
         to_label: label(to_side, current),
         meaning: meaning(from_side, to_side, current),
         options: options(releases, current, [{from, from_side}, {to, to_side}]),
         control?: Releases.control?(tenant_id),
         result: ReleaseCompare.compare(old, new),
         alerts: ReleaseCheck.compare(tenant_id, old, new),
         contracts: ReleaseContracts.compare(tenant_id, from_side, to_side),
         api_versions: ReleaseContracts.api_versions(tenant_id, from_side, to_side),
         contract_texts: %{},
         unreadable: Enum.uniq(old_unreadable ++ new_unreadable),
         open: MapSet.new(),
         lanes_open: MapSet.new(),
         texts: %{},
         editable: editable(to_side, user, tenant_id),
         variables: variables(from_side, to_side, current),
         picked: MapSet.new(),
         taken_out: %{}
       }}
    else
      :error -> {:error, "#{id} is not a comparison of tenant #{tenant_id}"}
      {:error, reason} -> {:error, reason}
    end
  end

  # A ready release on the right is changed from here. For each pipeline
  # it holds: the revision held, the latest save, what is live and the
  # revisions it can hold instead (the saves since what is live).
  defp editable(%{activated_at: nil} = release, user, tenant_id) do
    selection = release.selection || %{}

    rows =
      case Releases.candidate_pipelines(tenant_id) do
        {:ok, rows} -> Map.new(rows, &{to_string(&1.id), &1})
        :error -> %{}
      end

    %{
      id: release.id,
      ref: release.version || release.number,
      held: MapSet.new(Map.keys(selection)),
      pipelines:
        for {id, revision} <- selection, row = rows[id], into: %{} do
          {id,
           %{
             revision: revision,
             head: row.revision,
             live: row.released_revision,
             revisions: choosable(tenant_id, id, row, revision)
           }}
        end,
      can_write?: PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id))
    }
  end

  defp editable(_side, _user, _tenant_id), do: nil

  # A release's variables against the tenant's now, as information: the
  # one compared to, else the one compared from (`Releases.variable_check/1`).
  defp variables(from_side, to_side, current) do
    with %PipelineRelease{} = release <-
           Enum.find([to_side, from_side], &match?(%PipelineRelease{}, &1)),
         {:ok, [_ | _] = items, _unseen} <- Releases.variable_check(release) do
      %{label: label(release, current), items: items, imported?: release.imported_from != nil}
    else
      _none_or_logged -> nil
    end
  end

  defp choosable(tenant_id, id, row, held) do
    since = row.released_revision || 0

    revisions =
      case Revisions.whole_revisions(tenant_id, id) do
        {:ok, revisions} -> revisions
        {:error, _logged} -> []
      end

    # The latest save can be pinned without a version: `pin/2` writes it.
    [held, row.revision | Enum.filter(revisions, &(&1 > since))]
    |> Enum.uniq()
    |> Enum.sort(:desc)
  end

  defp read_releases(tenant_id, user) do
    case Releases.list(tenant_id, user) do
      {:ok, releases} -> {:ok, releases}
      {:error, error} -> {:error, "releases not readable in #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp side("live", _releases), do: {:ok, :live}
  defp side("saved", _releases), do: {:ok, :saved}

  defp side("pick:" <> ids, _releases) do
    {:ok, ids} = pick_ids(ids)
    {:ok, {:selected, ids}}
  end

  defp side(id, releases) do
    case Enum.find(releases, &(&1.id == id)) do
      nil -> {:error, "release #{id} is not one of the tenant's"}
      release -> {:ok, release}
    end
  end

  defp pick_ids(ids) do
    ids = String.split(ids, ",")

    if ids != [] and Enum.all?(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1))),
      do: {:ok, ids},
      else: :error
  end

  defp serve(tenant_id, side) do
    case Releases.served(tenant_id, side) do
      {:ok, pipelines, unreadable} -> {:ok, pipelines, unreadable}
      :error -> {:error, "the pipelines of #{inspect(label(side, nil))} could not be read"}
    end
  end

  defp current_id(releases) do
    releases
    |> Enum.filter(& &1.activated_at)
    |> Enum.max_by(& &1.activated_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      release -> release.id
    end
  end

  defp label(:live, _current), do: "Live"
  defp label(:saved, _current), do: "Saved"
  defp label({:selected, ids}, _current), do: "Selected (#{length(ids)})"

  defp label(release, current) do
    Releases.label(release) <>
      cond do
        is_nil(release.activated_at) -> " (ready)"
        release.id == current -> " (active)"
        true -> ""
      end
  end

  # What the comparison stands for, when it is one of the buttons'.
  defp meaning(:live, %{activated_at: nil} = release, _current),
    do: "What activating #{ref(release)} changes for traffic."

  defp meaning(:live, %{id: id} = release, current) when id != current,
    do: "What rolling back to #{ref(release)} changes for traffic."

  defp meaning(:live, :saved, _current),
    do: "What releasing everything saved would change for traffic."

  defp meaning(:live, {:selected, [_one]}, _current),
    do: "What releasing the selected pipeline would change for traffic."

  defp meaning(:live, {:selected, ids}, _current),
    do: "What releasing the #{length(ids)} selected pipelines would change for traffic."

  defp meaning(%{activated_at: %DateTime{}} = before, %{activated_at: %DateTime{}} = release, _),
    do: "What changed from #{ref(before)} to #{ref(release)}."

  defp meaning(_from, _to, _current), do: nil

  # A release in a sentence: by its version, else by its number (one made
  # live at once, or before releases had versions, has none).
  defp ref(%{version: version}) when is_binary(version), do: "release #{version}"
  defp ref(%{number: number}), do: "release #{number}"

  # A selection is offered only where it is one of the sides: the tab
  # cannot make up another.
  defp options(releases, current, sides) do
    picks = for {token, {:selected, _ids} = side} <- sides, do: {label(side, current), token}

    [{"Live", "live"}, {"Saved", "saved"}] ++
      Enum.uniq(picks) ++ Enum.map(releases, &{label(&1, current), &1.id})
  end

  @impl AlterneraWeb.Workbench.Item
  def title(state), do: "Compare · #{state.from_label} → #{state.to_label}"

  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true

  @impl AlterneraWeb.Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <button
      type="button"
      id={Workbench.pane_id("workbench-release-compare-swap", @pane)}
      phx-click="swap"
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-arrows-right-left" class="w-4 h-4 mr-1.5" /> Swap sides
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:current_user, assigns[:current_user])
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :p, assigns.dom_prefix <> "release-compare")

    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key} class="space-y-5">
      <.form
        for={%{}}
        id={"#{@p}-sides"}
        phx-change="sides"
        phx-target={@myself}
        class="flex flex-wrap items-center gap-2 text-sm"
      >
        <label for={"#{@p}-from"} class="text-gray-600 dark:text-gray-300">Compare</label>
        <.input
          type="select"
          id={"#{@p}-from"}
          name="from"
          value={@state.from}
          options={@state.options}
          control_size="sm"
          class="w-64"
        />
        <.icon name="hero-arrow-right" class="w-4 h-4 text-gray-500 dark:text-gray-400" />
        <label for={"#{@p}-to"} class="sr-only">with</label>
        <.input
          type="select"
          id={"#{@p}-to"}
          name="to"
          value={@state.to}
          options={@state.options}
          control_size="sm"
          class="w-64"
        />
      </.form>
      <p :if={@state.meaning} id={"#{@p}-meaning"} class="text-sm text-gray-600 dark:text-gray-300">
        {@state.meaning}
      </p>

      <.callout :if={not @state.control?} kind={:info}>
        Release control is off: what is saved is live.
      </.callout>
      <.callout :if={@state.unreadable != []} kind={:warning}>
        <:title>Left out</:title>
        {length(@state.unreadable)} pipeline(s) of an activated release cannot be read back at their revision.
      </.callout>

      <div id={"#{@p}-counts"} class="grid grid-cols-2 sm:grid-cols-4 gap-3">
        <ReleaseCompareView.count
          id={"#{@p}-count-added"}
          label="New"
          value={@state.result.counts.added}
        />
        <ReleaseCompareView.count
          id={"#{@p}-count-changed"}
          label="Changed"
          value={@state.result.counts.changed}
        />
        <ReleaseCompareView.count
          id={"#{@p}-count-removed"}
          label="Leaving"
          value={@state.result.counts.removed}
        />
        <ReleaseCompareView.count
          id={"#{@p}-count-same"}
          label="The same"
          value={@state.result.counts.same}
        />
      </div>

      <.alternera_section
        title="What runs, by host"
        description="The pipelines each host pattern runs, in evaluation order. A request also runs what a wider pattern (*.example.com, *) matches."
        padding="compact"
      >
        <p
          :if={@state.result.hosts == []}
          id={"#{@p}-hosts-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          No host runs anything different.
        </p>
        <div :if={@state.result.hosts != []} class="space-y-3">
          <ReleaseCompareView.lane
            :for={{lane, index} <- Enum.with_index(@state.result.hosts)}
            id={"#{@p}-host-#{index}"}
            lane={lane}
            index={index}
            all={MapSet.member?(@state.lanes_open, index)}
            target={@myself}
          />
        </div>
        <p
          :if={@state.result.unchanged_hosts > 0}
          id={"#{@p}-hosts-same"}
          class="mt-3 text-xs text-gray-500 dark:text-gray-400"
        >
          {ReleaseCompareView.hosts_same(@state.result.unchanged_hosts)}
        </p>
      </.alternera_section>

      <.alternera_section
        :if={@state[:alerts]}
        title="Alert rules"
        description="Rules are not part of a release and a release does not change them. These rules in Live watch something that differs between the two sides."
        padding="compact"
      >
        <:action>
          <.link
            navigate={~p"/alerts/rules"}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            Rules
          </.link>
        </:action>
        <p
          :if={@state.alerts.findings == []}
          id={"#{@p}-alerts-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          No rule watches something that differs.
        </p>
        <ul :if={@state.alerts.findings != []} class="space-y-3 text-sm" id={"#{@p}-alerts"}>
          <li
            :for={finding <- @state.alerts.findings}
            id={"#{@p}-alert-#{ReleaseCompareView.dom_safe(finding.id)}"}
          >
            <div class="flex flex-wrap items-center gap-2">
              <b>{finding.name}</b>
              <.alternera_badge color={alert_colour(finding.mark)}>
                {alert_mark(finding.mark)}
              </.alternera_badge>
              <.link
                :if={finding.kind == :own}
                navigate={~p"/alerts/rules?#{[rule: finding.id]}"}
                class="alternera-link text-xs"
              >
                Open the rule
              </.link>
            </div>
            <p class="text-xs text-gray-600 dark:text-gray-300 mt-0.5">
              <%= if finding.kind == :step do %>
                In {finding.pipeline_name}, step {List.first(finding.steps)}: {lower_first(
                  finding.after
                )}. It is part of the release.
              <% else %>
                In {finding.pipeline_name}. {finding.now} → {finding.after}.
              <% end %>
            </p>
          </li>
        </ul>
        <p
          :if={@state.alerts.untouched > 0}
          id={"#{@p}-alerts-same"}
          class="mt-3 text-xs text-gray-500 dark:text-gray-400"
        >
          {alerts_same(@state.alerts.untouched)}
        </p>
      </.alternera_section>

      <.alternera_section
        :if={@state[:variables]}
        title="Tenant variables"
        description={variables_description(@state.variables)}
        padding="compact"
      >
        <table id={"#{@p}-variables"} class="alternera-table alternera-table-compact text-sm">
          <thead>
            <tr>
              <th>Variable</th>
              <th>{@state.variables.label}</th>
              <th>Here</th>
              <th>State</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={item <- @state.variables.items} id={"#{@p}-variable-#{item.name}"}>
              <td class="font-mono break-all">{VariableManifest.reference(item)}</td>
              <td class="font-mono break-all">{shown_value(item, :suggestion)}</td>
              <td class="font-mono break-all">{shown_value(item, :current)}</td>
              <td><VariableManifestForm.status_badge status={item.status} /></td>
            </tr>
          </tbody>
        </table>
      </.alternera_section>

      <.alternera_section
        title="API versions"
        description="The released version of each API that a step with no version of its own reads."
        padding="compact"
      >
        <p
          :if={is_nil(@state.api_versions)}
          id={"#{@p}-api-versions-unreadable"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          The API versions of the two sides could not be read.
        </p>
        <%= if @state.api_versions do %>
          <p
            :for={{side, label} <- [from: @state.from_label, to: @state.to_label]}
            :if={@state.api_versions.unrecorded[side]}
            id={"#{@p}-api-versions-unrecorded-#{side}"}
            class="mb-2 text-xs text-gray-500 dark:text-gray-400"
          >
            {label} recorded no API versions: it was made before releases recorded them, so there is nothing to compare.
          </p>
          <p
            :if={
              @state.api_versions.entries == [] and
                not (@state.api_versions.unrecorded.from or @state.api_versions.unrecorded.to)
            }
            id={"#{@p}-api-versions-none"}
            class="text-sm text-gray-500 dark:text-gray-300"
          >
            Both use the same API versions.
          </p>
          <ul
            :if={@state.api_versions.entries != []}
            id={"#{@p}-api-versions"}
            class="space-y-1 text-sm"
          >
            <li
              :for={entry <- @state.api_versions.entries}
              id={"#{@p}-api-version-#{entry.id}"}
              data-status={entry.status}
              class="flex flex-wrap items-center gap-2"
            >
              <span class="font-medium text-gray-900 dark:text-gray-100">{entry.name}</span>
              <span class="font-mono text-gray-700 dark:text-gray-200">
                {api_version_change(entry)}
              </span>
              <.alternera_badge :if={entry.status == :added} color="sky">added</.alternera_badge>
              <.alternera_badge :if={entry.status == :removed} color="orange">
                removed
              </.alternera_badge>
            </li>
          </ul>
        <% end %>
      </.alternera_section>

      <.alternera_section
        title="Schemas and API definitions"
        description="A release pins every schema and API definition at the revision it was made with; these differ between the two sides."
        padding="compact"
      >
        <p
          :if={is_nil(@state.contracts)}
          id={"#{@p}-contracts-unreadable"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          The schemas and API definitions of the two sides could not be read.
        </p>
        <%= if @state.contracts do %>
          <p
            :for={{side, label} <- [from: @state.from_label, to: @state.to_label]}
            :if={@state.contracts.unpinned[side]}
            id={"#{@p}-contracts-unpinned-#{side}"}
            class="mb-2 text-xs text-gray-500 dark:text-gray-400"
          >
            {label} pinned no schemas or API definitions: it was made before releases pinned them, so there is nothing to compare.
          </p>
          <p
            :if={
              @state.contracts.entries == [] and
                not (@state.contracts.unpinned.from or @state.contracts.unpinned.to)
            }
            id={"#{@p}-contracts-none"}
            class="text-sm text-gray-500 dark:text-gray-300"
          >
            Both serve the same schemas and API definitions at the same revisions.
          </p>
          <div class="divide-y divide-gray-200 dark:divide-gray-700">
            <ReleaseCompareView.contract
              :for={entry <- @state.contracts.entries}
              id={"#{@p}-contract-#{ReleaseCompareView.dom_safe(entry.id)}-#{:erlang.phash2(entry.id)}"}
              entry={entry}
              text={Map.get(@state.contract_texts, entry.id)}
              target={@myself}
            />
          </div>
        <% end %>
      </.alternera_section>

      <.alternera_section title="Pipelines" padding="compact">
        <div
          :if={@state.editable}
          id={"#{@p}-edit"}
          class="mb-3 flex flex-wrap items-center gap-2 text-sm"
        >
          <label class="inline-flex items-center gap-2 text-gray-600 dark:text-gray-300">
            <input
              type="checkbox"
              id={"#{@p}-pick-all"}
              checked={all_picked?(@state)}
              phx-click="pick_all"
              phx-target={@myself}
              class="alternera-check"
            /> Tick the pipelines to take out of release {@state.editable.ref}.
          </label>
          <span class="flex-1"></span>
          <button
            type="button"
            id={"#{@p}-remove"}
            phx-click="remove"
            phx-target={@myself}
            disabled={not @state.editable.can_write? or MapSet.size(@state.picked) == 0}
            data-confirm={"Take #{MapSet.size(@state.picked)} pipeline(s) out of release #{@state.editable.ref}?"}
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            Remove from release ({MapSet.size(@state.picked)})
          </button>
        </div>
        <p
          :if={@state.result.pipelines == []}
          id={"#{@p}-pipelines-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          Both serve the same pipelines at the same revisions.
        </p>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <ReleaseCompareView.pipeline
            :for={entry <- @state.result.pipelines}
            id={"#{@p}-pipeline-#{entry.id}"}
            entry={entry}
            open={MapSet.member?(@state.open, entry.id)}
            text={Map.get(@state.texts, entry.id)}
            pickable={@state.editable && MapSet.member?(@state.editable.held, entry.id)}
            picked={MapSet.member?(@state.picked, entry.id)}
            pick_label={"Take #{entry.name} out of the release"}
            split={split?(edit(@state, entry.id))}
            split_hint={"Tick the changes to take out of release #{@state.editable && @state.editable.ref}."}
            change_label="Take this change out of the release"
            taken_out={Map.get(@state.taken_out, entry.id)}
            edit={edit(@state, entry.id)}
            watchers={
              if @state[:alerts], do: ReleaseCheck.watchers(@state.alerts, entry.id), else: %{}
            }
            target={@myself}
          />
        </div>
      </.alternera_section>
    </div>
    """
  end

  defp alert_mark(:no_call), do: "stops matching"
  defp alert_mark(:cannot_tell), do: "cannot tell"
  defp alert_mark(:keeps), do: "keeps matching"
  defp alert_mark(:raises_differently), do: "raises differently"

  defp alert_colour(:no_call), do: "orange"
  defp alert_colour(:keeps), do: "sky"
  defp alert_colour(_other), do: "gray"

  defp alerts_same(1), do: "1 other rule about these pipelines watches nothing that differs."
  defp alerts_same(n), do: "#{n} other rules about these pipelines watch nothing that differs."

  # Single changes can be taken out of a changed pipeline the release holds
  # when it is live: they go back as they are live.
  defp variables_description(%{imported?: true}),
    do:
      "The variables its pipelines reference: a plain one's value in the environment it was exported from, against this tenant's. Information only; Activate needs every one defined here."

  defp variables_description(_variables),
    do:
      "The variables its pipelines reference, against this tenant's. Information only; Activate needs every one defined here."

  defp api_version_change(%{status: :added, to: to}), do: to
  defp api_version_change(%{status: :removed, from: from}), do: from
  defp api_version_change(%{from: from, to: to}), do: "#{from} → #{to}"

  defp shown_value(%{kind: :secret}, _side), do: "(secret)"
  defp shown_value(item, side), do: Map.get(item, side) || "—"

  defp split?(%{live: live}) when live != nil, do: true
  defp split?(_edit), do: false

  defp edit(%{editable: nil}, _id), do: nil

  defp edit(%{editable: editable} = state, id) do
    case editable.pipelines[id] do
      nil ->
        nil

      pipeline ->
        Map.merge(pipeline, %{
          ref: editable.ref,
          can_write?: editable.can_write?,
          taken_out: Map.get(state.taken_out, id, MapSet.new())
        })
    end
  end

  defp all_picked?(%{editable: %{held: held}, picked: picked, result: result}) do
    shown = for entry <- result.pipelines, MapSet.member?(held, entry.id), do: entry.id
    shown != [] and Enum.all?(shown, &MapSet.member?(picked, &1))
  end

  # ---- Events --------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def handle_event("sides", %{"from" => from, "to" => to}, socket) do
    state = socket.assigns.state

    cond do
      {from, to} == {state.from, state.to} ->
        {:noreply, socket}

      from == to ->
        {:noreply, socket}

      true ->
        send(self(), {:workbench_open, workbench_key(from, to), socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  def handle_event("swap", _params, socket) do
    %{from: from, to: to} = socket.assigns.state
    send(self(), {:workbench_open, workbench_key(to, from), socket.assigns.tenant_id})
    {:noreply, socket}
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    open = socket.assigns.state.open

    open = if MapSet.member?(open, id), do: MapSet.delete(open, id), else: MapSet.put(open, id)
    {:noreply, put_state(socket, %{socket.assigns.state | open: open})}
  end

  def handle_event("lane_all", %{"index" => index}, socket) do
    state = socket.assigns.state

    lanes_open =
      case Integer.parse(index) do
        {index, ""} ->
          if MapSet.member?(state.lanes_open, index),
            do: MapSet.delete(state.lanes_open, index),
            else: MapSet.put(state.lanes_open, index)

        _invalid ->
          state.lanes_open
      end

    {:noreply, put_state(socket, %{state | lanes_open: lanes_open})}
  end

  def handle_event("text", %{"id" => id}, socket) do
    state = socket.assigns.state

    texts =
      case {Map.get(state.texts, id), entry(state, id)} do
        {nil, %{status: :changed, from: old, to: new}} ->
          Map.put(state.texts, id, FlowHistory.text_diff(old, new))

        {nil, _not_changed} ->
          state.texts

        {_shown, _entry} ->
          Map.delete(state.texts, id)
      end

    {:noreply, put_state(socket, %{state | texts: texts})}
  end

  # A schema's or API definition's text diff, read from its kept versions
  # once and dropped when hidden.
  def handle_event("contract_text", %{"id" => id}, socket) do
    %{state: state, tenant_id: tenant_id} = socket.assigns
    entries = (state.contracts && state.contracts.entries) || []

    texts =
      case {Map.get(state.contract_texts, id), Enum.find(entries, &(&1.id == id))} do
        {nil, %{} = entry} -> Map.put(state.contract_texts, id, contract_text(tenant_id, entry))
        {nil, nil} -> state.contract_texts
        {_shown, _entry} -> Map.delete(state.contract_texts, id)
      end

    {:noreply, put_state(socket, %{state | contract_texts: texts})}
  end

  def handle_event("canvas", %{"id" => id}, socket) do
    case entry(socket.assigns.state, id) do
      nil ->
        Logger.warning("[#{@log}] Open on canvas for #{id}, which the comparison does not hold")
        {:noreply, socket}

      entry ->
        send(self(), {:workbench_open, canvas_key(entry), socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  def handle_event("pick", %{"id" => id}, socket) do
    state = socket.assigns.state

    if state.editable && MapSet.member?(state.editable.held, id) do
      picked =
        if MapSet.member?(state.picked, id),
          do: MapSet.delete(state.picked, id),
          else: MapSet.put(state.picked, id)

      {:noreply, put_state(socket, %{state | picked: picked})}
    else
      Logger.warning("[#{@log}] Pick of #{id}, which no ready release here holds")
      {:noreply, socket}
    end
  end

  def handle_event("pick_all", _params, socket) do
    state = socket.assigns.state

    picked =
      if all_picked?(state),
        do: MapSet.new(),
        else:
          MapSet.new(
            for entry <- state.result.pipelines,
                MapSet.member?(state.editable.held, entry.id),
                do: entry.id
          )

    {:noreply, put_state(socket, %{state | picked: picked})}
  end

  def handle_event("take_out", %{"id" => id, "pick" => pick}, socket) do
    state = socket.assigns.state
    set = Map.get(state.taken_out, id, MapSet.new())
    # An opener and its Close go together (`ReleaseCompare` pairs them):
    # a pipeline holding one without the other is refused on save.
    together = [pick | Map.get((entry(state, id) || %{pairs: %{}}).pairs, pick, [])]

    set =
      if MapSet.member?(set, pick),
        do: Enum.reduce(together, set, &MapSet.delete(&2, &1)),
        else: Enum.reduce(together, set, &MapSet.put(&2, &1))

    {:noreply, put_state(socket, %{state | taken_out: Map.put(state.taken_out, id, set)})}
  end

  def handle_event("remove_changes", %{"id" => id}, socket) do
    %{state: state, tenant_id: tenant_id, current_user: user} = socket.assigns
    picks = state.taken_out |> Map.get(id, MapSet.new()) |> MapSet.to_list()

    with_edit(
      socket,
      picks != [],
      fn ->
        Releases.leave_out(tenant_id, state.editable.id, id, picks, user)
      end,
      "Took #{length(picks)} change(s) out of release #{state.editable && state.editable.ref}"
    )
  end

  def handle_event("pin_revision", %{"pipeline_id" => id, "revision" => "none"}, socket) do
    %{state: state, tenant_id: tenant_id, current_user: user} = socket.assigns

    if state.editable && MapSet.equal?(state.editable.held, MapSet.new([id])) do
      {:noreply,
       notify_error(socket, "A release must hold a pipeline: delete the release instead")}
    else
      with_edit(
        socket,
        true,
        fn ->
          Releases.change_selection(tenant_id, state.editable.id, user, remove: [id])
        end,
        "Took the pipeline out of release #{state.editable && state.editable.ref}"
      )
    end
  end

  def handle_event("pin_revision", %{"pipeline_id" => id, "revision" => revision}, socket) do
    %{state: state, tenant_id: tenant_id, current_user: user} = socket.assigns

    case Integer.parse(revision) do
      {revision, ""} ->
        with_edit(
          socket,
          true,
          fn ->
            Releases.change_selection(tenant_id, state.editable.id, user,
              revisions: %{id => revision}
            )
          end,
          "Release #{state.editable && state.editable.ref} holds revision #{revision}"
        )

      _invalid ->
        Logger.warning("[#{@log}] Revision #{inspect(revision)} for #{id} is no number")
        {:noreply, socket}
    end
  end

  def handle_event("remove", _params, socket) do
    %{state: state, tenant_id: tenant_id, current_user: user} = socket.assigns

    cond do
      is_nil(state.editable) or MapSet.size(state.picked) == 0 ->
        {:noreply, socket}

      not state.editable.can_write? ->
        access = PipelineWriteAccess.check(user, tenant_id)
        PipelineWriteAccess.log_refusal(@log, user, tenant_id, access)
        {:noreply, notify_error(socket, "You don't have permission to change a release")}

      MapSet.subset?(state.editable.held, state.picked) ->
        {:noreply,
         notify_error(socket, "A release must hold a pipeline: delete the release instead")}

      true ->
        remove(socket, state, tenant_id, user)
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)})")
    {:noreply, socket}
  end

  # Runs `change` on the release when there is something to do and the
  # user may, then reads the comparison again.
  defp with_edit(socket, wanted?, change, done) do
    %{state: state, tenant_id: tenant_id, current_user: user} = socket.assigns

    cond do
      is_nil(state.editable) or not wanted? ->
        {:noreply, socket}

      not state.editable.can_write? ->
        access = PipelineWriteAccess.check(user, tenant_id)
        PipelineWriteAccess.log_refusal(@log, user, tenant_id, access)
        {:noreply, notify_error(socket, "You don't have permission to change a release")}

      true ->
        with {:ok, _release} <- change.(),
             {:ok, fresh} <- reload(socket, tenant_id, user) do
          {:noreply, socket |> put_state(fresh) |> notify_success(done)}
        else
          {:error, reason} ->
            Logger.error(
              "[#{@log}] Changing release #{state.editable.id} failed: #{inspect(reason)}"
            )

            {:noreply, notify_error(socket, refusal(reason))}
        end
    end
  end

  # Why a change was refused, in the words of the check that refused it.
  defp refusal(%{errors: [_ | _] = errors}) do
    reasons =
      errors
      |> Enum.map(&(Map.get(&1, :message) || Exception.message(&1)))
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    if reasons == [],
      do: "The release could not be changed",
      else: "The release could not be changed: " <> Enum.join(reasons, "; ")
  end

  defp refusal(:release_not_ready),
    do: "The release could not be changed: it has been activated"

  defp refusal(_reason), do: "The release could not be changed"

  defp remove(socket, state, tenant_id, user) do
    picked = MapSet.to_list(state.picked)

    with {:ok, release} <-
           Releases.change_selection(tenant_id, state.editable.id, user, remove: picked),
         {:ok, fresh} <- reload(socket, tenant_id, user) do
      {:noreply,
       socket
       |> put_state(fresh)
       |> notify_success("Took #{length(picked)} pipeline(s) out of #{Releases.label(release)}")}
    else
      {:error, reason} ->
        Logger.error("[#{@log}] Removing #{inspect(picked)} failed: #{inspect(reason)}")
        {:noreply, notify_error(socket, "The release could not be changed")}
    end
  end

  # The comparison read again after the release changed: the cards that
  # are still there stay open.
  defp reload(socket, tenant_id, user) do
    "release-compare:" <> id = socket.assigns.key
    open = socket.assigns.state.open

    with {:ok, fresh} <- load(id, %{current_user: user, tenant_id: tenant_id}) do
      ids = MapSet.new(fresh.result.pipelines, & &1.id)
      {:ok, %{fresh | open: MapSet.intersection(open, ids)}}
    end
  end

  # Logged by `ReleaseContracts.text/2` when it cannot be read.
  defp contract_text(tenant_id, entry) do
    case ReleaseContracts.text(tenant_id, entry) do
      {:ok, lines} -> lines
      :error -> :error
    end
  end

  defp entry(state, id), do: Enum.find(state.result.pipelines, &(&1.id == id))

  # A changed pipeline opens on History comparing its two revisions; a new
  # or leaving one at the revision the side holds.
  defp canvas_key(%{status: :changed} = entry),
    do: "pipeline-flow:#{entry.id}?compare=#{entry.from_revision},#{entry.to_revision}"

  defp canvas_key(%{status: :added} = entry),
    do: "pipeline-flow:#{entry.id}?revision=#{entry.to_revision}"

  defp canvas_key(%{status: :removed} = entry),
    do: "pipeline-flow:#{entry.id}?revision=#{entry.from_revision}"

  defp put_state(socket, state) do
    send(self(), {:workbench_item_state, socket.assigns.key, state})
    assign(socket, :state, state)
  end

  defp lower_first(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest
  defp lower_first(text), do: text
end
