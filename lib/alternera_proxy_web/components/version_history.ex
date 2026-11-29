defmodule AlterneraProxyWeb.Components.VersionHistory do
  @moduledoc """
  Reusable LiveComponent for viewing version history of any PaperTrail-tracked resource.

  Works with Test.Version, Pipeline.Version, and Tenant.Version.

  ## Usage

      <.live_component
        module={AlterneraProxyWeb.Components.VersionHistory}
        id="test-version-history"
        version_module={AlterneraProxy.Testing.Test.Version}
        resource_id={@test.id}
        tenant_id={@tenant_id}
        resource_label="Test"
      />

  `focus_version` (a version id, optional) opens that version's changes,
  once per id given: the pipeline editor's Tests panel links a test
  history's version this way. Only a version on a loaded page opens.

  A resource tracked as snapshots (`Pipeline`: every version holds the
  whole definition) lists, per version, what changed since the version
  before it, as one tracked as changes only does; restoring a version
  writes the whole state it holds.

  `restore_details` (optional) is a function of a version that renders
  what its Restore should be read with, drawn above the button in the
  version's changes: an API definition's history lists there the schemas
  that differ from the version (`Workbench.ApiDefinitionHistoryItem`).

  `can_restore` (default `true`) is whether the viewer may write the resource.
  With `false` the Restore button is not rendered and a `restore_version`
  event is refused: the parent gets `{:version_restore_refused, resource_id}`
  and owns the message, since only it knows why the viewer may not write.
  """

  use AlterneraProxyWeb, :live_component

  require Ash.Query
  require Logger

  alias AlterneraProxy.ExportImport.VersionCompare
  alias AlterneraProxy.Testing.TestDisplayMasking
  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.PipelinesLive.LastMatch
  alias AshPaperTrail.Resource.Info, as: PaperTrailInfo

  @versions_per_page 20

  def mount(socket) do
    {:ok,
     socket
     |> assign(:versions, [])
     |> assign(:changed, %{})
     |> assign(:loading, true)
     |> assign(:page, 1)
     |> assign(:has_more, false)
     |> assign(:selected_versions, MapSet.new())
     |> assign(:comparing, false)
     |> assign(:comparison_diff, nil)
     |> assign(:expanded_version, nil)
     |> assign(:focused_version, nil)}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:can_restore, fn -> true end)
      |> assign_new(:restore_details, fn -> nil end)
      |> assign_masking_scope()
      |> focus_version(assigns[:focus_version])

    socket =
      if socket.assigns.loading do
        load_versions(socket)
      else
        socket
      end

    {:ok, socket}
  end

  # A focus given once opens its version; the user's own toggles stand
  # until another version is given.
  defp focus_version(socket, nil), do: socket
  defp focus_version(%{assigns: %{focused_version: id}} = socket, id), do: socket

  defp focus_version(socket, id),
    do: assign(socket, expanded_version: id, focused_version: id)

  def render(assigns) do
    ~H"""
    <div id={@id} class="space-y-4" data-palette-section={"#{@resource_label} History"}>
      <%!-- Header with compare button --%>
      <div class="flex items-center justify-between">
        <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300">
          {@resource_label} History
        </h3>
        <div class="flex items-center gap-2">
          <%= if MapSet.size(@selected_versions) == 2 do %>
            <button
              type="button"
              phx-click="compare_versions"
              phx-target={@myself}
              class="alternera-btn alternera-btn-outline alternera-btn-xs py-1"
            >
              <span class="hero-arrows-right-left w-3.5 h-3.5 mr-1" /> Compare Selected
            </button>
          <% end %>
          <%= if MapSet.size(@selected_versions) > 0 do %>
            <button
              type="button"
              phx-click="clear_selection"
              phx-target={@myself}
              class="text-xs text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200"
            >
              Clear
            </button>
          <% end %>
        </div>
      </div>

      <%!-- Comparison diff view --%>
      <%= if @comparing && @comparison_diff do %>
        <div class="bg-white dark:bg-gray-800 border border-indigo-200 dark:border-indigo-800 rounded-lg p-4 mb-4">
          <div class="flex items-center justify-between mb-3">
            <h4 class="text-sm font-semibold text-indigo-700 dark:text-indigo-300">
              Version Comparison
            </h4>
            <button
              aria-label="Close comparison"
              type="button"
              phx-click="close_comparison"
              phx-target={@myself}
              class="text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
            >
              <span class="hero-x-mark w-4 h-4" />
            </button>
          </div>
          <VersionDiff.version_changes changes={@comparison_diff.changed} />
        </div>
      <% end %>

      <%!-- Version timeline --%>
      <%= if @versions == [] do %>
        <div class="py-6 text-center">
          <span class="hero-clock w-8 h-8 mx-auto text-gray-300 dark:text-gray-600 mb-2" />
          <p class="text-sm text-gray-500 dark:text-gray-300">
            No version history yet.
          </p>
          <p class="text-xs text-gray-600 dark:text-gray-300 mt-1">
            Changes made from now on will be tracked here.
          </p>
        </div>
      <% else %>
        <div class="space-y-2">
          <div
            :for={version <- @versions}
            class={[
              "border rounded-lg overflow-hidden transition-colors",
              MapSet.member?(@selected_versions, version.id) &&
                "border-indigo-300 dark:border-indigo-700 bg-indigo-50/50 dark:bg-indigo-900/20",
              !MapSet.member?(@selected_versions, version.id) &&
                "border-gray-200 dark:border-gray-700"
            ]}
          >
            <%!-- Bound once per row: the timestamp was formatted three times
                 and the expanded check evaluated three times on the same
                 element. --%>
            <% expanded = @expanded_version == version.id %>
            <% timestamp = format_timestamp(version.version_inserted_at, assigns[:current_user]) %>
            <% changes_id = "version-#{version.id}-changes" %>

            <%!-- Version header row --%>
            <div class="flex items-center gap-3 px-3 py-2">
              <%!-- Selection checkbox --%>
              <label class="flex-shrink-0">
                <input
                  type="checkbox"
                  checked={MapSet.member?(@selected_versions, version.id)}
                  phx-click="toggle_version_select"
                  phx-target={@myself}
                  phx-value-version-id={version.id}
                  aria-label={"Select the version from #{timestamp} for comparison"}
                  class="alternera-check"
                />
              </label>

              <%!-- Action badge --%>
              <span class={[
                "inline-flex items-center px-1.5 py-0.5 text-[10px] font-semibold rounded",
                version.version_action_type == :create &&
                  "alternera-pill-green",
                version.version_action_type == :update &&
                  "alternera-pill-blue",
                version.version_action_type == :destroy &&
                  "alternera-pill-red"
              ]}>
                {version.version_action_type}
              </span>

              <%!-- Action name --%>
              <span
                :if={to_string(version.version_action_name) != to_string(version.version_action_type)}
                class="text-xs text-gray-500 dark:text-gray-300 font-mono"
              >
                {version.version_action_name}
              </span>

              <%!-- Changed fields summary --%>
              <span class="text-xs text-gray-600 dark:text-gray-300">
                {fields_text(Map.get(@changed, version.id, %{}))}
              </span>

              <%!-- Spacer --%>
              <div class="flex-1" />

              <%!-- Timestamp --%>
              <span class="text-xs text-gray-500 dark:text-gray-300 tabular-nums">
                {timestamp}
              </span>

              <%!-- Expand toggle --%>
              <%!-- The name stays put across states: aria-expanded already says
                   open or closed, and a control that renames itself
                   ("Show…"/"Hide…") announces the state twice and cannot be
                   found again by the name it was found by. --%>
              <button
                type="button"
                phx-click="toggle_expand"
                phx-target={@myself}
                phx-value-version-id={version.id}
                aria-expanded={to_string(expanded)}
                aria-controls={expanded && changes_id}
                aria-label={"Changes from #{timestamp}"}
                class="text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
              >
                <.icon
                  name="hero-chevron-down"
                  class={
                    "w-4 h-4 transition-transform duration-150 " <>
                      if(expanded, do: "rotate-180", else: "")
                  }
                />
              </button>
            </div>

            <%!-- Expanded changes --%>
            <%= if expanded do %>
              <div
                id={changes_id}
                class="px-3 py-3 border-t border-gray-200 dark:border-gray-700 bg-gray-50/50 dark:bg-gray-800/50"
              >
                <div class="space-y-2">
                  <%!-- What a test's version holds is shown as the viewer may
                       see it; restoring the version writes what it holds. --%>
                  <div
                    :for={
                      {field, value} <-
                        Enum.sort(shown_changed(version, @changed, @masking_scope))
                    }
                    class="flex items-start gap-2 text-xs"
                  >
                    <span class="font-mono font-semibold text-gray-600 dark:text-gray-300 min-w-[120px]">
                      {field}:
                    </span>
                    <%!-- A text (a schema's YAML source) and a map's JSON
                         keep their lines; a long one scrolls. --%>
                    <span
                      class="font-mono text-gray-800 dark:text-gray-200 break-all whitespace-pre-wrap max-h-80 overflow-y-auto"
                      phx-no-format
                    >{format_change_value(value)}</span>
                  </div>
                </div>

                <%!-- What the parent shows before a restore (`restore_details`) --%>
                <%= if @restore_details && version.version_action_type != :destroy do %>
                  <div class="mt-3 pt-3 border-t border-gray-200 dark:border-gray-700">
                    {@restore_details.(version)}
                  </div>
                <% end %>

                <%!-- Restore button --%>
                <%= if @can_restore and version.version_action_type != :destroy do %>
                  <div class="mt-3 pt-3 border-t border-gray-200 dark:border-gray-700">
                    <button
                      type="button"
                      phx-click="restore_version"
                      phx-target={@myself}
                      phx-value-version-id={version.id}
                      data-confirm="Are you sure you want to restore this version? A new version record will be created."
                      class="inline-flex items-center px-2 py-1 text-xs font-medium rounded bg-amber-100 text-amber-700 hover:bg-amber-200 dark:bg-amber-900 dark:text-amber-300 dark:hover:bg-amber-800"
                    >
                      <span class="hero-arrow-uturn-left w-3 h-3 mr-1" /> Restore this version
                    </button>
                  </div>
                <% end %>
              </div>
            <% end %>
          </div>
        </div>

        <%!-- Load more --%>
        <%= if @has_more do %>
          <div class="text-center pt-2">
            <button
              type="button"
              phx-click="load_more"
              phx-target={@myself}
              class="text-sm text-indigo-600 hover:text-indigo-800 dark:text-indigo-400 dark:hover:text-indigo-300"
            >
              Load more...
            </button>
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  # Event handlers

  def handle_event("toggle_version_select", %{"version-id" => version_id}, socket) do
    selected = socket.assigns.selected_versions

    selected =
      if MapSet.member?(selected, version_id) do
        MapSet.delete(selected, version_id)
      else
        # Only allow 2 selections
        if MapSet.size(selected) >= 2 do
          selected
          |> MapSet.to_list()
          |> Enum.sort()
          |> tl()
          |> MapSet.new()
          |> MapSet.put(version_id)
        else
          MapSet.put(selected, version_id)
        end
      end

    {:noreply, assign(socket, :selected_versions, selected)}
  end

  def handle_event("compare_versions", _params, socket) do
    [id_a, id_b] = socket.assigns.selected_versions |> MapSet.to_list() |> Enum.sort()
    versions = socket.assigns.versions

    version_a = Enum.find(versions, &(&1.id == id_a))
    version_b = Enum.find(versions, &(&1.id == id_b))

    if version_a && version_b do
      # Ensure chronological order (older first)
      {va, vb} =
        if DateTime.compare(version_a.version_inserted_at, version_b.version_inserted_at) == :lt,
          do: {version_a, version_b},
          else: {version_b, version_a}

      # The diff is rendered, so it is taken between what the viewer may see
      # of each version.
      scope = socket.assigns.masking_scope
      resource = version_to_resource_module(socket.assigns.version_module)

      diff =
        VersionCompare.compare(
          %{va | changes: va |> shown_changes(scope) |> without_derived(resource)},
          %{vb | changes: vb |> shown_changes(scope) |> without_derived(resource)}
        )

      {:noreply, socket |> assign(:comparing, true) |> assign(:comparison_diff, diff)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_comparison", _params, socket) do
    {:noreply, socket |> assign(:comparing, false) |> assign(:comparison_diff, nil)}
  end

  def handle_event("clear_selection", _params, socket) do
    {:noreply,
     socket
     |> assign(:selected_versions, MapSet.new())
     |> assign(:comparing, false)
     |> assign(:comparison_diff, nil)}
  end

  def handle_event("toggle_expand", %{"version-id" => version_id}, socket) do
    expanded =
      if socket.assigns.expanded_version == version_id, do: nil, else: version_id

    {:noreply, assign(socket, :expanded_version, expanded)}
  end

  def handle_event("load_more", _params, socket) do
    socket = assign(socket, :page, socket.assigns.page + 1)
    {:noreply, load_versions(socket)}
  end

  def handle_event(
        "restore_version",
        %{"version-id" => version_id},
        %{assigns: %{can_restore: false}} = socket
      ) do
    actor = Map.get(socket.assigns, :current_user)

    Logger.warning(
      "restore_version refused for #{socket.assigns.resource_label} " <>
        "#{socket.assigns.resource_id} (version #{version_id}), user " <>
        "#{inspect(actor && actor.id)}: the history was opened read-only"
    )

    send(self(), {:version_restore_refused, socket.assigns.resource_id})
    {:noreply, socket}
  end

  def handle_event("restore_version", %{"version-id" => version_id}, socket) do
    version = Enum.find(socket.assigns.versions, &(&1.id == version_id))

    if version && version.changes do
      case apply_restore(socket, version.changes) do
        {:ok, _resource} ->
          # Reload versions to show the new restore version entry
          socket =
            socket
            |> assign(:versions, [])
            |> assign(:page, 1)
            |> assign(:loading, true)
            |> load_versions()

          send(self(), {:version_restored, socket.assigns.resource_id})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to restore version: #{inspect(error)}")
          send(self(), {:version_restore_failed, socket.assigns.resource_id})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # A test's versions hold the values the test held: a response header, a
  # body, the header a condition matches on. They are shown under the
  # viewer's scope (`TestDisplayMasking`), read when the component gets its
  # viewer and again when the viewer or the tenant changes. The versions of
  # the other resources hold no recorded data and are shown as they are.
  defp assign_masking_scope(socket) do
    assigns = socket.assigns
    user = Map.get(assigns, :current_user)
    tenant_id = Map.get(assigns, :tenant_id)
    viewer = {assigns.version_module, user && Map.get(user, :id), tenant_id}

    cond do
      assigns[:masking_viewer] == viewer ->
        socket

      TestDisplayMasking.test_versions?(assigns.version_module) ->
        socket
        |> assign(:masking_viewer, viewer)
        |> assign(:masking_scope, TestDisplayMasking.scope(user, tenant_id))

      true ->
        socket
        |> assign(:masking_viewer, viewer)
        |> assign(:masking_scope, :unmasked)
    end
  end

  defp shown_changes(version, scope),
    do: TestDisplayMasking.version_changes(version.changes || %{}, scope)

  # What the version changed (`changed_fields/3`), as the viewer may see it.
  defp shown_changed(version, changed, scope),
    do: TestDisplayMasking.version_changes(Map.get(changed, version.id, %{}), scope)

  # Restore logic

  # A tenant's `disabled` is a super admin's switch, not a setting a version
  # restore brings back: replaying it let a tenant admin re-enable a tenant
  # a super admin had disabled, and the `Tenant` policy now refuses the whole
  # restore for anyone else if it is in the changes.
  defp restore_skips?(AlterneraProxy.Accounts.Tenant, "disabled"), do: true
  # A pipeline's revision names a save; the restore is a save of its own
  # and takes the next one (`Pipelines.Changes.BumpRevision`).
  defp restore_skips?(AlterneraProxy.Pipelines.Pipeline, "revision"), do: true
  # A schema's name and format cannot change (its `:update` takes neither),
  # and its revision is the restore's own (`SchemaRegistry.LockedSave`).
  defp restore_skips?(AlterneraProxy.Pipelines.Schema, key)
       when key in ["name", "format", "revision"],
       do: true

  # Restoring an API definition's version restores its document only, its
  # text and the map read from it (a decision): its name, description and labels are the definition's
  # settings, its hosts or site and namespace say where it applies (a site
  # since deleted, or a namespace another definition took, would refuse the
  # whole restore), and its revision and schema revisions are the save's own
  # (`SchemaRegistry.LockedSave`, `ApiDefinitions.record_schema_revisions/2`).
  # The schemas that differ are restored one by one
  # (`Workbench.ApiDefinitionHistoryItem`).
  defp restore_skips?(AlterneraProxy.Pipelines.ApiDefinition, key),
    do: key not in ["source", "document"]

  defp restore_skips?(_resource_module, _key), do: false

  defp apply_restore(socket, changes) do
    resource_module = version_to_resource_module(socket.assigns.version_module)
    resource_id = socket.assigns.resource_id
    tenant_id = Map.get(socket.assigns, :tenant_id)
    actor = Map.get(socket.assigns, :current_user)

    auth_opts =
      if actor,
        do: [actor: actor],
        else: [authorize?: false]

    read_opts =
      if tenant_id,
        do: Keyword.put(auth_opts, :tenant, tenant_id),
        else: auth_opts

    case Ash.get(resource_module, resource_id, read_opts) do
      {:ok, resource} ->
        # Convert string keys to atoms, filter to only known update fields
        params =
          changes
          |> Map.reject(fn {key, _val} ->
            key in ["id", "tenant_id", "type"] or restore_skips?(resource_module, key)
          end)
          |> Enum.reduce(%{}, fn {key, val}, acc ->
            try do
              Map.put(acc, String.to_existing_atom(key), val)
            rescue
              ArgumentError ->
                Logger.warning("Skipping unknown field in version restore: #{key}")
                acc
            end
          end)

        update_opts =
          if tenant_id,
            do: Keyword.put(auth_opts, :tenant, tenant_id),
            else: auth_opts

        # The page restoring it is the change's origin (`Changes.Meta`), so a
        # live Tests or Pipelines list does not mark its own restore as
        # someone else's change. A component runs in its LiveView's process.
        resource
        |> Ash.Changeset.for_update(
          :update,
          params,
          Keyword.put(update_opts, :context, %{change_origin: self()})
        )
        |> Ash.update(update_opts)

      {:error, error} ->
        {:error, error}
    end
  end

  defp version_to_resource_module(version_module) do
    # AlterneraProxy.Testing.Test.Version -> AlterneraProxy.Testing.Test
    version_module
    |> Module.split()
    |> List.delete_at(-1)
    |> Module.concat()
  end

  # Data loading

  defp load_versions(socket) do
    version_module = socket.assigns.version_module
    resource_id = socket.assigns.resource_id
    tenant_id = Map.get(socket.assigns, :tenant_id)
    page = socket.assigns.page

    query =
      version_module
      |> Ash.Query.filter(version_source_id == ^resource_id)
      |> Ash.Query.sort(version_inserted_at: :desc)
      |> Ash.Query.limit(@versions_per_page + 1)
      |> Ash.Query.offset((page - 1) * @versions_per_page)

    read_opts =
      if tenant_id,
        do: [authorize?: false, tenant: tenant_id],
        else: [authorize?: false]

    case Ash.read(query, read_opts) do
      {:ok, results} ->
        has_more = length(results) > @versions_per_page
        versions = Enum.take(results, @versions_per_page)

        existing = if page > 1, do: socket.assigns.versions, else: []
        changed = if page > 1, do: socket.assigns.changed, else: %{}

        # The row after the page, when there is one, is the version before
        # the page's oldest.
        before_page = Enum.at(results, @versions_per_page)

        socket
        |> assign(:versions, existing ++ versions)
        |> assign(:changed, Map.merge(changed, changed_fields(socket, versions, before_page)))
        |> assign(:has_more, has_more)
        |> assign(:loading, false)

      {:error, error} ->
        Logger.error("Failed to load versions: #{inspect(error)}")
        assign(socket, :loading, false)
    end
  end

  # What each version changed, by version id. A changes-only version holds
  # just that; a snapshot holds every field, so it is compared with the
  # version before it (the next one in the newest-first list, or
  # `before_page` for the page's oldest; the first version changed all).
  defp changed_fields(socket, versions, before_page) do
    resource = version_to_resource_module(socket.assigns.version_module)

    if PaperTrailInfo.change_tracking_mode(resource) == :snapshot do
      versions
      |> Enum.zip(Enum.drop(versions, 1) ++ [before_page])
      |> Map.new(fn {version, previous} ->
        {version.id,
         (version.changes || %{})
         |> snapshot_diff(previous && previous.changes)
         |> without_derived(resource)}
      end)
    else
      Map.new(versions, &{&1.id, &1.changes || %{}})
    end
  end

  # A stored schema's body and an API definition's document are read from
  # their text (`source`, `Pipelines.YamlSource`): where a version has the
  # text, it alone is shown and compared, line by line.
  defp without_derived(%{"source" => _source} = changes, AlterneraProxy.Pipelines.Schema),
    do: Map.delete(changes, "body")

  defp without_derived(%{"source" => _source} = changes, AlterneraProxy.Pipelines.ApiDefinition),
    do: Map.delete(changes, "document")

  defp without_derived(changes, _resource), do: changes

  defp snapshot_diff(changes, nil), do: changes

  defp snapshot_diff(changes, previous),
    do: Map.reject(changes, fn {field, value} -> Map.get(previous, field) == value end)

  # Helpers

  defp format_timestamp(nil, _user), do: ""
  defp format_timestamp(at, user), do: LastMatch.absolute_time(at, user)

  defp fields_text(changed) when map_size(changed) == 1, do: "1 field"
  defp fields_text(changed), do: "#{map_size(changed)} fields"

  defp format_change_value(value) when is_map(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, json} -> json
      _ -> inspect(value)
    end
  end

  defp format_change_value(value) when is_list(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, json} -> json
      _ -> inspect(value)
    end
  end

  # A one-line value is cut; a text of several lines (a stored YAML source)
  # is what the version holds, shown whole as a map's JSON is.
  defp format_change_value(value) when is_binary(value) do
    if String.length(value) > 200 and not String.contains?(value, "\n") do
      String.slice(value, 0, 200) <> "..."
    else
      value
    end
  end

  defp format_change_value(value), do: inspect(value)
end
