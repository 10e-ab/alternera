defmodule AlterneraProxyWeb.ResourcesLive do
  @moduledoc """
  The Resources page (spec 069, slice S2): the records of the resources the
  build's resource packages define, for the current tenant.

    * `/resources` (`:index`) lists the hosted resources (`Resources.Registry`)
      grouped by package, each with its number of records.
    * `/resources/:resource` (`:show`, the full name `finance.currency`)
      shows a resource's records in a grid of its `list_fields`, 50 a page,
      sorted by a clicked heading and narrowed by one filter, all three kept
      in the URL (`ResourcesLive.Grid`). A resource with a `screen` shows
      that LiveComponent instead (`view/1`).

  Every read and write goes through `Resources.Records` with the context
  `%{tenant_id, actor}`, so the resource's own policies decide in the end.
  The page shows the write controls (**New record**, **Edit**, **Delete**,
  **Restore**, **Import CSV**) only to a writer (`can_write?/2`: the system
  actor, or the tenant administrator role), and every write event checks
  that again, and the licence, on the server: a forged event is refused and
  logged.

  The record form is `ResourcesLive.RecordForm`; **History**, **Compare** and
  **Restore** are `ResourcesLive.History`; **Export CSV** is
  `AlterneraProxyWeb.ResourceExportController`, **Import CSV** an upload,
  a preview (`Records.preview_csv/3`) and the import's report
  (`Records.import_csv/3`).

  When this node does not serve resources (`AlterneraProxy.Resources`:
  no `:resources` licence, or a licence gained after boot, which needs a
  restart) the page shows a callout saying which and reads nothing, and
  every event is refused.
  """

  use AlterneraProxyWeb, :live_view

  require Logger

  alias AlterneraProxy.Resources.Host
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.ResourcesLive.Grid
  alias AlterneraProxyWeb.ResourcesLive.History
  alias AlterneraProxyWeb.ResourcesLive.RecordForm
  alias AlterneraProxyWeb.Settings.Shared.TimezoneHelpers

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  # A reference select lists at most this many target records.
  @reference_options 200

  @write_events ~w(new_record edit_record save_record delete_record restore_version
                   restore_deleted open_import preview_csv run_import)

  @doc """
  Whether `user` may write the records of `tenant_id`: the system actor (a
  licensed super admin) or the tenant administrator role
  (`Resources.Host`).
  """
  @spec can_write?(map() | nil, String.t() | nil) :: boolean()
  def can_write?(nil, _tenant_id), do: false
  def can_write?(_user, nil), do: false

  def can_write?(user, tenant_id),
    do: Host.system_actor?(user) or Host.role_allows?(user, tenant_id, :write)

  @doc "What the show page draws for `entry`: its own `screen`, or the generated grid."
  @spec view(Registry.entry()) :: {:screen, module()} | :grid
  def view(%{screen: screen}) when is_atom(screen) and not is_nil(screen), do: {:screen, screen}
  def view(_entry), do: :grid

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Resources")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(:availability, AlterneraProxy.Resources.availability())
     |> assign(:licensed, AlterneraProxy.Resources.available?())
     |> assign(:can_write, can_write?(user, tenant_id))
     |> assign(:groups, [])
     |> assign(:entry, nil)
     |> assign(:grid, nil)
     |> assign(:records, [])
     |> assign(:count, 0)
     |> assign(:ref_labels, %{})
     |> assign(:list_error, nil)
     |> assign(:page_error, nil)
     |> assign(:filter_form, filter_form(nil))
     |> reset_panels()
     |> allow_upload(:csv, accept: ~w(.csv), max_entries: 1, max_file_size: 5_000_000)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :index ->
        {:noreply,
         socket |> assign(:entry, nil) |> assign(:page_title, "Resources") |> load_groups()}

      :show ->
        show(socket, params)
    end
  end

  defp show(socket, %{"resource" => name} = params) do
    case Registry.get(name) do
      nil ->
        Logger.warning("Resources page: unknown resource #{inspect(name)}")

        {:noreply,
         socket
         |> put_flash(:error, "There is no resource #{name}")
         |> push_navigate(to: page_path(socket, "/resources"))}

      entry ->
        socket =
          if socket.assigns.entry && socket.assigns.entry.name == entry.name,
            do: socket,
            else: reset_panels(socket)

        grid = Grid.parse(entry, params)

        {:noreply,
         socket
         |> assign(:entry, entry)
         |> assign(:page_title, entry.label)
         |> assign(:grid, grid)
         |> assign(:filter_form, filter_form(grid.filter))
         |> load_records()}
    end
  end

  # ---- Loading -------------------------------------------------------------

  defp ctx(socket), do: %{tenant_id: socket.assigns.tenant_id, actor: socket.assigns.current_user}

  defp readable?(socket), do: socket.assigns.licensed and socket.assigns.tenant_id != nil

  defp load_groups(socket) do
    if readable?(socket) do
      groups =
        Registry.all()
        |> Enum.chunk_by(& &1.package_id)
        |> Enum.map(fn [first | _] = entries ->
          %{package_id: first.package_id, resources: Enum.map(entries, &{&1, count(&1, socket)})}
        end)

      assign(socket, :groups, groups)
    else
      assign(socket, :groups, [])
    end
  end

  defp count(entry, socket) do
    case Records.list(entry, ctx(socket), limit: 1) do
      {:ok, %{count: count}} ->
        count

      {:error, error} ->
        Logger.error("Resources page: could not count #{entry.name}: #{inspect(error)}")
        nil
    end
  end

  defp load_records(%{assigns: %{entry: entry, grid: grid}} = socket) do
    if readable?(socket) and view(entry) == :grid,
      do: list_records(socket, entry, grid),
      else: assign(socket, records: [], count: 0, ref_labels: %{}, list_error: nil)
  end

  defp list_records(socket, entry, grid) do
    with {:ok, opts} <- Grid.list_opts(entry, ctx(socket), grid),
         {:ok, %{records: records, count: count}} <- Records.list(entry, ctx(socket), opts) do
      assign(socket,
        records: records,
        count: count,
        ref_labels: Grid.reference_labels(entry, ctx(socket), records, entry.list_fields),
        list_error: nil
      )
    else
      :no_match ->
        assign(socket, records: [], count: 0, ref_labels: %{}, list_error: nil)

      {:error, error} ->
        Logger.warning("Resources page: listing #{entry.name} failed: #{inspect(error)}")

        assign(socket,
          records: [],
          count: 0,
          ref_labels: %{},
          list_error: "The filter could not be applied: " <> messages(error)
        )
    end
  end

  defp reset_panels(socket) do
    socket
    |> assign(:form, nil)
    |> assign(:form_mode, nil)
    |> assign(:form_fields, [])
    |> assign(:form_record, nil)
    |> assign(:form_options, %{})
    |> assign(:form_errors, [])
    |> assign(:history, nil)
    |> assign(:show_deleted, false)
    |> assign(:deleted, [])
    |> assign(:deleted_actors, %{})
    |> assign(:import, nil)
  end

  defp filter_form(nil), do: to_form(%{"field" => "", "op" => "eq", "value" => ""}, as: :filter)

  defp filter_form(filter),
    do:
      to_form(%{"field" => filter.field, "op" => filter.op, "value" => filter.value}, as: :filter)

  # ---- Events --------------------------------------------------------------

  @impl true
  def handle_event(event, params, socket) do
    user = socket.assigns.current_user

    cond do
      AlterneraProxy.Resources.availability() == {:error, :restart_needed} ->
        refuse(socket, event, "Resources need a restart of this node to start")

      not AlterneraProxy.Resources.available?() ->
        refuse(socket, event, "Licensing does not cover resources for this installation")

      is_nil(socket.assigns.entry) ->
        refuse(socket, event, "Open a resource first")

      event in @write_events and not can_write?(user, socket.assigns.tenant_id) ->
        refuse(socket, event, "Only a tenant administrator may change these records")

      true ->
        event(event, params, socket)
    end
  end

  defp refuse(socket, event, message) do
    Logger.warning(
      "Resources page: refused #{inspect(event)} for user #{socket.assigns.current_user.id} in " <>
        "tenant #{inspect(socket.assigns.tenant_id)}: #{message}"
    )

    {:noreply, put_flash(socket, :error, message)}
  end

  # The grid

  defp event("sort", %{"field" => field}, socket),
    do: {:noreply, patch_grid(socket, Grid.toggle_sort(socket.assigns.grid, field))}

  defp event("page", %{"page" => page}, socket) do
    grid =
      Grid.parse(socket.assigns.entry, Map.put(Grid.to_params(socket.assigns.grid), "page", page))

    {:noreply, patch_grid(socket, grid)}
  end

  defp event("filter", %{"filter" => filter}, socket) do
    params = socket.assigns.grid |> Grid.to_params() |> Map.drop(["page"]) |> Map.merge(filter)
    {:noreply, patch_grid(socket, Grid.parse(socket.assigns.entry, params))}
  end

  defp event("clear_filter", _params, socket),
    do: {:noreply, patch_grid(socket, %{socket.assigns.grid | filter: nil, page: 1})}

  defp event("dismiss_error", _params, socket), do: {:noreply, assign(socket, :page_error, nil)}

  # The record form

  defp event("new_record", _params, socket), do: {:noreply, open_form(socket, :create, nil)}

  defp event("edit_record", %{"id" => id}, socket) do
    with_record(socket, id, fn record -> {:noreply, open_form(socket, :update, record)} end)
  end

  defp event("validate_record", %{"record" => params}, socket),
    do: {:noreply, assign(socket, :form, RecordForm.to_record_form(params))}

  defp event("save_record", %{"record" => params}, socket) do
    %{entry: entry, form_fields: fields, form_mode: mode, form_record: record} = socket.assigns
    values = RecordForm.submit_params(fields, params, mode)

    result =
      case mode do
        :create -> Records.create(entry, ctx(socket), values)
        :update -> Records.update(entry, ctx(socket), record, values)
      end

    case result do
      {:ok, _record} ->
        {:noreply,
         socket
         |> close_form()
         |> put_flash(:info, if(mode == :create, do: "Record created", else: "Record saved"))
         |> load_records()}

      {:error, error} ->
        Logger.warning(
          "Resources page: saving a #{entry.name} record was refused: #{inspect(error)}"
        )

        {on_fields, base} = RecordForm.split_errors(fields, Records.field_errors(error))

        {:noreply,
         socket
         |> assign(:form, RecordForm.to_record_form(params, on_fields))
         |> assign(:form_errors, base)}
    end
  end

  defp event("close_form", _params, socket), do: {:noreply, close_form(socket)}

  defp event("delete_record", %{"id" => id}, socket) do
    with_record(socket, id, fn record ->
      case Records.delete(socket.assigns.entry, ctx(socket), record) do
        :ok ->
          {:noreply,
           socket |> assign(:page_error, nil) |> put_flash(:info, "Record deleted") |> reload()}

        {:error, error} ->
          Logger.warning(
            "Resources page: deleting #{socket.assigns.entry.name} #{id} was refused: #{inspect(error)}"
          )

          {:noreply,
           assign(socket, :page_error, "The record was not deleted: " <> messages(error))}
      end
    end)
  end

  # History

  defp event("show_history", %{"id" => id}, socket), do: {:noreply, open_history(socket, id)}

  defp event("toggle_version", %{"version" => version_id}, socket) do
    update_history(socket, fn history ->
      selected =
        if version_id in history.selected,
          do: List.delete(history.selected, version_id),
          else: Enum.take([version_id | history.selected], 2)

      %{history | selected: selected}
    end)
  end

  defp event("compare_versions", _params, socket) do
    update_history(socket, fn history ->
      case Enum.map(history.selected, &find_version(history.rows, &1)) do
        [%{} = a, %{} = b] -> %{history | compare: History.ordered(a, b)}
        _ -> history
      end
    end)
  end

  defp event("close_compare", _params, socket),
    do: update_history(socket, &%{&1 | compare: nil})

  defp event("restore_version", %{"version" => version_id}, socket) do
    case socket.assigns.history && find_version(socket.assigns.history.rows, version_id) do
      %{} = version ->
        restore(socket, version, fn socket -> open_history(socket, version.version_source_id) end)

      _ ->
        Logger.warning("Resources page: restore of unknown version #{inspect(version_id)}")
        {:noreply, put_flash(socket, :error, "That version is not in the history shown")}
    end
  end

  defp event("close_history", _params, socket), do: {:noreply, assign(socket, :history, nil)}

  # Deleted records

  defp event("toggle_deleted", _params, socket) do
    if socket.assigns.show_deleted,
      do: {:noreply, assign(socket, :show_deleted, false)},
      else: {:noreply, socket |> assign(:show_deleted, true) |> load_deleted()}
  end

  defp event("restore_deleted", %{"version" => version_id}, socket) do
    case Enum.find(socket.assigns.deleted, &(to_string(&1.id) == version_id)) do
      %{} = version ->
        restore(socket, version, & &1)

      nil ->
        Logger.warning(
          "Resources page: restore of unknown deleted version #{inspect(version_id)}"
        )

        {:noreply, put_flash(socket, :error, "That record is not in the deleted list")}
    end
  end

  # CSV import

  defp event("open_import", _params, socket),
    do: {:noreply, assign(socket, :import, %{csv: nil, preview: nil, report: nil, error: nil})}

  defp event("validate_csv", _params, socket), do: {:noreply, socket}

  defp event("cancel_csv", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :csv, ref)}

  defp event("preview_csv", _params, socket) do
    contents =
      consume_uploaded_entries(socket, :csv, fn %{path: path}, _entry ->
        case File.read(path) do
          {:ok, csv} ->
            {:ok, {:ok, csv}}

          {:error, reason} ->
            Logger.error("Resources page: could not read the uploaded CSV: #{inspect(reason)}")
            {:ok, {:error, reason}}
        end
      end)

    case contents do
      [{:ok, csv}] -> {:noreply, preview(socket, csv)}
      [{:error, _reason}] -> {:noreply, import_error(socket, "The file could not be read")}
      [] -> {:noreply, import_error(socket, "Choose a CSV file first")}
    end
  end

  defp event("run_import", _params, socket) do
    case socket.assigns.import do
      %{csv: csv} when is_binary(csv) ->
        case Records.import_csv(socket.assigns.entry, ctx(socket), csv) do
          {:ok, report} ->
            {:noreply,
             socket
             |> assign(:import, %{socket.assigns.import | report: report, preview: nil})
             |> reload()}

          {:error, error} ->
            Logger.warning(
              "Resources page: CSV import into #{socket.assigns.entry.name} refused: #{inspect(error)}"
            )

            {:noreply, import_error(socket, file_error(error))}
        end

      _ ->
        Logger.warning("Resources page: run_import without a previewed file")
        {:noreply, import_error(socket, "Preview a file before importing it")}
    end
  end

  defp event("close_import", _params, socket), do: {:noreply, assign(socket, :import, nil)}

  defp event(event, params, socket) do
    Logger.warning("Resources page: ignoring #{inspect(event)} (#{inspect(params)})")
    {:noreply, socket}
  end

  # ---- Event helpers -------------------------------------------------------

  defp patch_grid(socket, grid) do
    push_patch(socket,
      to: page_path(socket, "/resources/#{socket.assigns.entry.name}", Grid.to_params(grid))
    )
  end

  defp page_path(socket, base, params \\ %{}), do: href(socket.assigns.tenant_query, base, params)

  @doc false
  # A page path with the per-tab tenant (`tenant_query`) and `params`.
  def href(tenant_query, base, params \\ %{}) do
    query = Map.merge(tenant_query, params)
    if query == %{}, do: base, else: base <> "?" <> URI.encode_query(query)
  end

  @doc false
  # A DOM id part for a resource name: `finance.currency` is `finance-currency`.
  def dom(name), do: String.replace(name, ".", "-")

  defp with_record(socket, id, fun) do
    case Records.get(socket.assigns.entry, ctx(socket), {:id, id}) do
      {:ok, record} ->
        fun.(record)

      {:error, error} ->
        Logger.warning(
          "Resources page: #{socket.assigns.entry.name} #{inspect(id)} not found: #{inspect(error)}"
        )

        {:noreply, socket |> put_flash(:error, "That record no longer exists") |> reload()}
    end
  end

  defp open_form(socket, mode, record) do
    entry = socket.assigns.entry
    fields = RecordForm.fields(entry, mode)

    socket
    |> assign(:form_mode, mode)
    |> assign(:form_fields, fields)
    |> assign(:form_record, record)
    |> assign(:form_options, reference_options(socket, fields, record))
    |> assign(:form_errors, [])
    |> assign(:form, RecordForm.to_record_form(RecordForm.params(fields, record)))
  end

  defp close_form(socket) do
    assign(socket,
      form: nil,
      form_mode: nil,
      form_record: nil,
      form_errors: [],
      form_options: %{}
    )
  end

  # A reference field's choices: the target's records by lookup key, the
  # record itself left out of a reference to its own resource.
  defp reference_options(socket, fields, record) do
    for %{kind: {:reference, target, _rel}, key: key} <- fields, into: %{} do
      own_id =
        record && target.module == socket.assigns.entry.module &&
          Map.get(record, Grid.primary_key(target))

      options =
        case Records.list(target, ctx(socket), limit: @reference_options) do
          {:ok, %{records: records}} ->
            for record <- records,
                id = Map.get(record, Grid.primary_key(target)),
                id != own_id,
                do: {Grid.key_of(target, record), id}

          {:error, error} ->
            Logger.error(
              "Resources page: could not list #{target.name} for a reference select: #{inspect(error)}"
            )

            []
        end

      {key, options}
    end
  end

  defp open_history(socket, record_id) do
    entry = socket.assigns.entry

    case Records.versions(entry, ctx(socket), record_id) do
      {:ok, versions} ->
        refs = History.reference_labels(entry, ctx(socket), versions)
        rows = History.rows(versions, refs)
        label = versions |> List.first() |> history_label(entry, record_id)

        assign(socket, :history, %{
          record_id: record_id,
          label: label,
          rows: rows,
          refs: refs,
          actors: History.actor_labels(versions),
          selected: [],
          compare: nil,
          errors: []
        })

      {:error, error} ->
        Logger.error(
          "Resources page: could not read the history of #{entry.name} #{inspect(record_id)}: #{inspect(error)}"
        )

        put_flash(socket, :error, "The history could not be read")
    end
  end

  defp history_label(nil, _entry, record_id), do: to_string(record_id)

  defp history_label(version, entry, record_id) do
    case entry.lookup_key && History.snapshot(version)[to_string(entry.lookup_key)] do
      nil -> to_string(record_id)
      key -> History.text(key)
    end
  end

  defp update_history(%{assigns: %{history: nil}} = socket, _fun), do: {:noreply, socket}

  defp update_history(socket, fun),
    do: {:noreply, assign(socket, :history, fun.(socket.assigns.history))}

  defp find_version(rows, version_id) do
    Enum.find_value(rows, fn %{version: version} ->
      if to_string(version.id) == version_id, do: version
    end)
  end

  # Restores `version`; `after_restore` refreshes what showed it.
  defp restore(socket, version, after_restore) do
    case Records.restore(socket.assigns.entry, ctx(socket), version) do
      {:ok, _record} ->
        {:noreply, socket |> put_flash(:info, "Version restored") |> reload() |> after_restore.()}

      {:error, error} ->
        Logger.warning(
          "Resources page: restoring version #{version.id} was refused: #{inspect(error)}"
        )

        message = "The version was not restored: " <> messages(error)

        socket =
          if socket.assigns.history,
            do: assign(socket, :history, %{socket.assigns.history | errors: [message]}),
            else: assign(socket, :page_error, message)

        {:noreply, socket}
    end
  end

  defp reload(socket) do
    socket = load_records(socket)
    if socket.assigns.show_deleted, do: load_deleted(socket), else: socket
  end

  defp load_deleted(socket) do
    case Records.deleted(socket.assigns.entry, ctx(socket)) do
      {:ok, versions} ->
        assign(socket, deleted: versions, deleted_actors: History.actor_labels(versions))

      {:error, error} ->
        Logger.error(
          "Resources page: could not list deleted #{socket.assigns.entry.name}: #{inspect(error)}"
        )

        assign(socket, deleted: [], page_error: "The deleted records could not be read")
    end
  end

  defp preview(socket, csv) do
    case Records.preview_csv(socket.assigns.entry, ctx(socket), csv) do
      {:ok, preview} ->
        assign(socket, :import, %{csv: csv, preview: preview, report: nil, error: nil})

      {:error, error} ->
        Logger.warning(
          "Resources page: CSV preview for #{socket.assigns.entry.name} refused: #{inspect(error)}"
        )

        import_error(socket, file_error(error))
    end
  end

  defp import_error(socket, message) do
    import = socket.assigns.import || %{csv: nil, preview: nil, report: nil, error: nil}
    assign(socket, :import, %{import | error: message, csv: nil, preview: nil})
  end

  defp file_error(:empty), do: "The file is empty."

  defp file_error({:unknown_columns, columns}),
    do: "Unknown columns: #{Enum.join(columns, ", ")}."

  defp file_error({:unreadable, message}), do: "The file could not be read as CSV: #{message}"

  defp messages(error), do: error |> Records.field_errors() |> Enum.map_join("; ", &message/1)

  defp message(%{field: nil, message: message}), do: message
  defp message(%{field: field, message: message}), do: "#{Grid.heading(field)}: #{message}"

  # ---- Render helpers ------------------------------------------------------

  attr :groups, :list, required: true
  attr :tenant_query, :map, required: true

  # The hosted resources, a card per package.
  defp resource_index(assigns) do
    ~H"""
    <div id="resource-index" class="space-y-6">
      <p
        :if={@groups == []}
        id="resource-index-empty"
        class="text-sm text-gray-500 dark:text-gray-300"
      >
        This installation is built without resource packages.
      </p>
      <div :for={group <- @groups} id={"resource-package-#{group.package_id}"}>
        <.alternera_section title={group.package_id} padding="compact">
          <table class="alternera-table text-sm">
            <thead>
              <tr>
                <th>Resource</th>
                <th>Description</th>
                <th class="text-right">Records</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{entry, count} <- group.resources} id={"resource-#{dom(entry.name)}"}>
                <td class="whitespace-nowrap">
                  <.link
                    id={"resource-link-#{dom(entry.name)}"}
                    navigate={href(@tenant_query, "/resources/#{entry.name}")}
                    class="font-medium text-blue-600 dark:text-blue-400 hover:underline"
                  >
                    {entry.label}
                  </.link>
                  <div class="text-xs font-mono text-gray-500 dark:text-gray-300">{entry.name}</div>
                </td>
                <td class="text-gray-600 dark:text-gray-300">{entry.description}</td>
                <td class="text-right font-mono" data-count>
                  {if count, do: count, else: "?"}
                </td>
              </tr>
            </tbody>
          </table>
        </.alternera_section>
      </div>
    </div>
    """
  end

  attr :pair, :any, required: true
  attr :refs, :map, default: %{}
  attr :timezone, :string, required: true

  # Two versions side by side, older first (**Compare**).
  defp comparison(assigns) do
    {older, newer} = assigns.pair

    assigns =
      assign(assigns,
        older: older,
        newer: newer,
        rows: History.compare(older, newer, assigns.refs)
      )

    ~H"""
    <div id="history-comparison" class="alternera-card p-4">
      <div class="mb-3 flex items-center gap-2">
        <h3 class="text-sm font-semibold text-gray-900 dark:text-white">Comparison</h3>
        <span class="flex-1"></span>
        <button
          type="button"
          id="history-close-compare"
          phx-click="close_compare"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Close
        </button>
      </div>
      <table class="alternera-table alternera-table-compact text-sm">
        <thead>
          <tr>
            <th>Field</th>
            <th>{History.action(@older)} {time(@older.version_inserted_at, @timezone)}</th>
            <th>{History.action(@newer)} {time(@newer.version_inserted_at, @timezone)}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={"compare-#{row.field}"} data-differs={to_string(row.differs?)}>
            <td class="font-mono">
              {row.field}
              <.alternera_badge :if={row.differs?} color="amber">differs</.alternera_badge>
            </td>
            <td class={["font-mono", row.differs? && "font-semibold"]}>{History.text(row.a)}</td>
            <td class={["font-mono", row.differs? && "font-semibold"]}>{History.text(row.b)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc false
  def action_color(%{version_action_type: :create}), do: "green"
  def action_color(%{version_action_type: :destroy}), do: "red"
  def action_color(_version), do: "blue"

  @doc false
  def cell(record, field, ref_labels) do
    value = Map.get(record, field)

    case Map.get(ref_labels, field) do
      nil -> Grid.text(value)
      labels -> Map.get(labels, value) || Grid.text(value)
    end
  end

  @doc false
  def time(timestamp, timezone), do: FormatHelpers.format_timestamp(timestamp, timezone)

  @doc false
  def deleted_key(entry, version) do
    case entry.lookup_key && History.snapshot(version)[to_string(entry.lookup_key)] do
      nil -> to_string(version.version_source_id)
      key -> History.text(key)
    end
  end

  @doc false
  def sort_dir(%{sort: {field, dir}}, field), do: dir
  def sort_dir(_grid, _field), do: nil

  @doc false
  def errors_of(row), do: Enum.map_join(row.errors, "; ", &message/1)

  @doc false
  def upload_error(:too_large), do: "The file is larger than 5 MB."
  def upload_error(:not_accepted), do: "Choose a .csv file."
  def upload_error(:too_many_files), do: "Choose one file."
  def upload_error(error), do: inspect(error)
end
