defmodule AlterneraProxyWeb.TenantShow.ContextSection do
  @moduledoc """
  The tenant page's **Context** page, in its Assistant group: what the assistant gives a model
  to read in this tenant, part by part, with the size of each
  (`AlterneraProxy.Mcp.ContextReport`), the tenant's own text for any part
  (`Assistant.ContextOverrides`) and the tenant's notes.

  The report is measured as a model API backend sends it, with the compact
  tool list, for the current user and the tenant's data-access level. It
  builds the tool definitions, which takes a few hundred milliseconds, so
  it is built when the component first gets its tenant and again after a
  save, never on a render. Each row's **Show** renders that part's text;
  only one row is open at a time, with its text, its editor or its
  comparison.

  **Overrides.** A part the tenant may edit (the system prompt, the guide's
  core and topics, each tool's description) has **Edit**, a textarea with
  the live size against the part's budget, saved through
  `ContextOverrides.put/5` with the shipped text's hash; a **Modified**
  badge once saved; **Compare**, the shipped text against the tenant's in
  the line diff the Release compare draws (`Components.VersionDiff`,
  `DiffHelper.numbered_diff/2`); **Restore**, which deletes the override
  (`restore/3`); and, when the shipped text changed on a release since the
  edit (`:stale`), a notice with **Keep** (`keep/4`, the new hash) beside
  Restore. **Restore all** at the top restores every part. A save and a
  restore are confirmed and the flash says the size change. Tool
  descriptions reach every MCP client of the tenant, and the tools table
  says so.

  **Notes** (`Assistant.TenantConfig`, `notes`) are added to the end of the
  system prompt in every conversation in the tenant
  (`PageContext.notes_block/1`). Tenant admins (and super admins with
  `:super_admin_bypass`) edit them in a form whose counter shows the bytes
  used of `TenantConfig.notes_max_bytes/0` and the tokens they add to every
  request; anyone else reads them. A save acts as the current user, whose
  policies are the authorization; a refusal is logged and shown under the
  field.

  Sizes are shown in kilobytes (1,024 bytes; bytes under one) with the
  exact bytes on hover, tokens as an estimate at four bytes each, and a
  part's budget in the same unit, so the two are never confused.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Mcp.ContextReport
  alias AlterneraProxy.Settings
  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.DiffHelper
  alias AlterneraProxyWeb.Plugs.McpNormalizeInput

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:report, nil)
     |> assign(:open, nil)
     |> assign(:editor, nil)
     |> assign(:notes, nil)
     |> assign(:form_error, nil)
     |> assign(:notes_max, TenantConfig.notes_max_bytes())}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)

    socket =
      if socket.assigns.tenant_id == tenant.id do
        socket
      else
        notes = TenantConfig.get(tenant.id).notes

        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:can_edit?, can_edit?(current_user, assigns[:is_tenant_admin] == true))
        |> assign(:notes, notes)
        |> assign(:open, nil)
        |> assign(:editor, nil)
        |> assign(:form_error, nil)
        |> assign_notes_form(notes || "", [])
        |> build_report()
      end

    {:ok, socket}
  end

  ## Events: showing

  @impl true
  def handle_event("toggle_part", %{"id" => id}, socket) do
    {:noreply, toggle(socket, {id, :text})}
  end

  def handle_event("toggle_tools", _params, socket) do
    {:noreply, toggle(socket, {"compact_tools", :tools})}
  end

  def handle_event("compare_part", %{"id" => id}, socket) do
    {:noreply, toggle(socket, {id, :compare})}
  end

  ## Events: overrides

  def handle_event("edit_part", %{"id" => id}, socket) do
    with_edit_rights(socket, "edit #{id}", fn ->
      case find_part(socket, id) do
        %{part: key} = part when is_binary(key) ->
          {:noreply,
           socket
           |> assign(:open, {id, :edit})
           |> assign(:editor, %{part: part, errors: [], error: nil})
           |> assign_editor_form(part.edited || part.shipped, [])}

        _not_editable ->
          Logger.warning(
            "[TenantShow.ContextSection] edit of a part that is none: #{inspect(id)}"
          )

          {:noreply, socket}
      end
    end)
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, socket |> assign(:open, nil) |> assign(:editor, nil)}
  end

  def handle_event("validate_part", %{"override" => %{"text" => text}}, socket) do
    case socket.assigns.editor do
      nil ->
        {:noreply, socket}

      editor ->
        {:noreply,
         socket |> assign(:editor, %{editor | error: nil}) |> assign_editor_form(text, [])}
    end
  end

  def handle_event("save_part", %{"override" => %{"text" => text}}, socket) do
    with_edit_rights(socket, "save a part", fn ->
      case socket.assigns.editor do
        nil ->
          {:noreply, socket}

        %{part: part} = editor ->
          %{tenant_id: tenant_id, current_user: user} = socket.assigns

          case ContextOverrides.put(tenant_id, part.part, text, part.shipped, user) do
            {:ok, _override} ->
              Logger.info(
                "[TenantShow.ContextSection] #{part.part} of tenant #{tenant_id} overridden by #{user.id}"
              )

              # A tool's row stays in view: the tools table is kept open.
              socket =
                socket
                |> assign(:open, if(tool?(part), do: {"compact_tools", :tools}))
                |> assign(:editor, nil)
                |> build_report()

              after_part = find_part(socket, part.id)

              {:noreply,
               notify(
                 socket,
                 {:success, "#{part.label} saved: #{size_change(part.bytes, after_part.bytes)}"}
               )}

            {:error, error} ->
              Logger.error(
                "[TenantShow.ContextSection] #{part.part} of tenant #{tenant_id} not saved for " <>
                  "#{user.id}: #{inspect(error)}"
              )

              {field_errors, other} = split_errors(error, :text)

              {:noreply,
               socket
               |> assign(:editor, %{editor | error: other})
               |> assign_editor_form(text, field_errors)}
          end
      end
    end)
  end

  # A switch: turns an item off (a row of `Assistant.ContextSwitch`) or
  # back on (the row goes). The tools table stays open after a tool's.
  def handle_event("toggle_item", %{"item" => item}, socket) do
    with_edit_rights(socket, "switch #{item}", fn ->
      case Enum.find(switchable_parts(socket.assigns.report), &(&1.item == item)) do
        nil ->
          Logger.warning(
            "[TenantShow.ContextSection] switch of an item that is none: #{inspect(item)}"
          )

          {:noreply, socket}

        part ->
          switch_item(socket, part)
      end
    end)
  end

  def handle_event("restore_part", %{"id" => id}, socket) do
    with_edit_rights(socket, "restore #{id}", fn ->
      case find_part(socket, id) do
        %{part: key} = part when is_binary(key) ->
          %{tenant_id: tenant_id, current_user: user} = socket.assigns

          case ContextOverrides.restore(tenant_id, key, user) do
            :ok ->
              Logger.info(
                "[TenantShow.ContextSection] #{key} of tenant #{tenant_id} restored by #{user.id}"
              )

              socket =
                socket
                |> assign(:open, if(tool?(part), do: {"compact_tools", :tools}))
                |> assign(:editor, nil)
                |> build_report()

              after_part = find_part(socket, id)

              {:noreply,
               notify(
                 socket,
                 {:success,
                  "#{part.label} restored to the shipped text: " <>
                    size_change(part.bytes, after_part.bytes)}
               )}

            {:error, error} ->
              Logger.error(
                "[TenantShow.ContextSection] #{key} of tenant #{tenant_id} not restored for " <>
                  "#{user.id}: #{inspect(error)}"
              )

              {:noreply,
               notify(
                 socket,
                 {:error, "#{part.label} was not restored: #{ErrorMessage.human(error)}"}
               )}
          end

        _not_editable ->
          Logger.warning(
            "[TenantShow.ContextSection] restore of a part that is none: #{inspect(id)}"
          )

          {:noreply, socket}
      end
    end)
  end

  def handle_event("keep_part", %{"id" => id}, socket) do
    with_edit_rights(socket, "keep #{id}", fn ->
      case find_part(socket, id) do
        %{part: key, status: :stale} = part ->
          %{tenant_id: tenant_id, current_user: user} = socket.assigns

          case ContextOverrides.keep(tenant_id, key, part.shipped, user) do
            {:ok, _override} ->
              Logger.info(
                "[TenantShow.ContextSection] #{key} of tenant #{tenant_id} kept over the new " <>
                  "shipped text by #{user.id}"
              )

              {:noreply,
               socket
               |> assign(:open, nil)
               |> build_report()
               |> notify({:success, "#{part.label}: your text is kept"})}

            {:error, error} ->
              Logger.error(
                "[TenantShow.ContextSection] #{key} of tenant #{tenant_id} not kept for " <>
                  "#{user.id}: #{inspect(error)}"
              )

              {:noreply,
               notify(
                 socket,
                 {:error, "#{part.label} was not kept: #{ErrorMessage.human(error)}"}
               )}
          end

        _not_stale ->
          Logger.warning(
            "[TenantShow.ContextSection] keep of a part that is not stale: #{inspect(id)}"
          )

          {:noreply, socket}
      end
    end)
  end

  def handle_event("restore_all", _params, socket) do
    with_edit_rights(socket, "restore every part", fn ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns
      before = socket.assigns.report.totals.every_request

      case ContextOverrides.restore_all(tenant_id, user) do
        {:ok, count} ->
          Logger.info(
            "[TenantShow.ContextSection] #{count} override(s) of tenant #{tenant_id} restored by #{user.id}"
          )

          socket = socket |> assign(:open, nil) |> assign(:editor, nil) |> build_report()

          {:noreply,
           notify(
             socket,
             {:success,
              "#{count} part#{if count == 1, do: "", else: "s"} restored to the shipped text; " <>
                "every request: #{size_change(before, socket.assigns.report.totals.every_request)}"}
           )}

        {:error, error} ->
          Logger.error(
            "[TenantShow.ContextSection] overrides of tenant #{tenant_id} not restored for " <>
              "#{user.id}: #{inspect(error)}"
          )

          {:noreply,
           notify(socket, {:error, "Not every part was restored: #{ErrorMessage.human(error)}"})}
      end
    end)
  end

  ## Events: notes

  def handle_event("validate_notes", %{"notes" => %{"text" => text}}, socket) do
    {:noreply, socket |> assign(:form_error, nil) |> assign_notes_form(text, [])}
  end

  def handle_event("save_notes", %{"notes" => %{"text" => text}}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    if socket.assigns.can_edit? do
      case TenantConfig.put(tenant_id, %{notes: text}, user) do
        {:ok, settings} ->
          Logger.info(
            "[TenantShow.ContextSection] notes of tenant #{tenant_id} saved by #{user.id}"
          )

          {:noreply,
           socket
           |> notify({:success, "Notes saved"})
           |> assign(:notes, settings.notes)
           |> assign(:form_error, nil)
           |> assign_notes_form(settings.notes || "", [])
           |> build_report()}

        {:error, error} ->
          Logger.error(
            "[TenantShow.ContextSection] notes of tenant #{tenant_id} not saved for #{user.id}: #{inspect(error)}"
          )

          {field_errors, other} = split_errors(error, :notes)

          {:noreply,
           socket
           |> assign(:form_error, other)
           |> assign_notes_form(text, field_errors)}
      end
    else
      Logger.warning(
        "[TenantShow.ContextSection] notes save refused for user #{user.id} " <>
          "in tenant #{tenant_id}: not a tenant admin"
      )

      {:noreply, socket}
    end
  end

  ## The report

  defp build_report(socket) do
    %{tenant_id: tenant_id, current_user: user, notes: notes} = socket.assigns

    report =
      ContextReport.build(tenant_id, user,
        data_access: Settings.get_assistant_data_access(tenant_id),
        notes: notes,
        user_name: user.name || to_string(user.email),
        available: &McpNormalizeInput.available_tools/1
      )

    socket
    |> assign(:report, report)
    |> assign(:every_request_parts, report.every_request ++ List.wrap(report.notes))
    |> assign(:overridden, Enum.count(all_parts(report), &(&1.status in [:modified, :stale])))
    |> assign(:stale, Enum.count(all_parts(report), &(&1.status == :stale)))
  end

  defp all_parts(report), do: report.every_request ++ report.tools ++ report.guide

  defp switchable_parts(report),
    do: Enum.filter(report.tools ++ report.areas ++ report.guide, &is_binary(&1.item))

  defp switch_item(socket, part) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    {verb, result} = flip(tenant_id, part, user)

    case result do
      {:error, error} ->
        Logger.error(
          "[TenantShow.ContextSection] #{part.item} of tenant #{tenant_id} not turned #{verb} " <>
            "for #{user.id}: #{inspect(error)}"
        )

        {:noreply,
         notify(
           socket,
           {:error, "#{part.label} was not turned #{verb}: #{ErrorMessage.human(error)}"}
         )}

      _ok ->
        Logger.info(
          "[TenantShow.ContextSection] #{part.item} of tenant #{tenant_id} turned #{verb} by #{user.id}"
        )

        socket =
          socket
          |> assign(
            :open,
            if(tool?(part), do: {"compact_tools", :tools}, else: socket.assigns.open)
          )
          |> assign(:editor, nil)
          |> build_report()

        {:noreply, notify(socket, {:success, switched_message(part, verb)})}
    end
  end

  defp flip(tenant_id, %{enabled?: true, item: item}, user),
    do: {"off", ContextOverrides.disable(tenant_id, item, user)}

  defp flip(tenant_id, %{enabled?: false, item: item}, user),
    do: {"on", ContextOverrides.enable(tenant_id, item, user)}

  defp switched_message(part, "off"),
    do: "#{part.label} turned off: the assistant no longer gets it in this tenant."

  defp switched_message(part, "on"), do: "#{part.label} turned back on."

  defp tool?(%{id: "tool:" <> _name}), do: true
  defp tool?(_part), do: false

  defp find_part(socket, id), do: Enum.find(all_parts(socket.assigns.report), &(&1.id == id))

  # One row open at a time; the same request on the open row closes it.
  defp toggle(socket, open) do
    if socket.assigns.open == open,
      do: socket |> assign(:open, nil) |> assign(:editor, nil),
      else: socket |> assign(:open, open) |> assign(:editor, nil)
  end

  ## The editor

  defp assign_editor_form(socket, text, errors) do
    editor = socket.assigns.editor
    max = ContextOverrides.max_bytes(editor.part.part)

    socket
    |> assign(:editor_form, to_form(%{"text" => text}, as: :override, errors: errors))
    |> assign(:editor_bytes, byte_size(text))
    |> assign(:editor_max, max)
  end

  ## The notes form

  defp assign_notes_form(socket, text, errors) do
    trimmed = String.trim(text)

    socket
    |> assign(:notes_form, to_form(%{"text" => text}, as: :notes, errors: errors))
    |> assign(:notes_bytes, byte_size(trimmed))
    |> assign(:notes_tokens, ContextReport.tokens(byte_size(PageContext.notes_block(text))))
  end

  # The field's error under the field, and one sentence for the rest (a
  # denial, a settings row that could not be read).
  defp split_errors(%Ash.Error.Invalid{errors: errors}, field) do
    {fields, rest} =
      Enum.split_with(errors, fn
        %{field: ^field} -> true
        %{fields: [^field | _]} -> true
        _error -> false
      end)

    field_errors = Enum.map(fields, &{:text, {ErrorMessage.field_message(&1), []}})

    other =
      case rest do
        [] -> nil
        rest -> Enum.map_join(rest, "; ", &ErrorMessage.human/1)
      end

    {field_errors, other}
  end

  defp split_errors(:not_read, _field),
    do: {[], "The tenant's assistant settings could not be read"}

  defp split_errors(error, _field), do: {[], ErrorMessage.human(error)}

  ## Authorization

  defp can_edit?(user, tenant_admin?) do
    tenant_admin? or
      (user.is_super_admin == true and
         AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass))
  end

  defp with_edit_rights(socket, what, fun) do
    if socket.assigns.can_edit? do
      fun.()
    else
      Logger.warning(
        "[TenantShow.ContextSection] #{what} refused for user #{socket.assigns.current_user.id} " <>
          "in tenant #{socket.assigns.tenant_id}: not a tenant admin"
      )

      {:noreply, socket}
    end
  end

  defp notify(socket, msg) do
    send(self(), {:context_section_notify, msg})
    socket
  end

  ## Sizes

  @doc "A size for the page: bytes under a kilobyte, else kilobytes (1,024 bytes) with one decimal."
  @spec size(non_neg_integer()) :: String.t()
  def size(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  def size(bytes) when is_integer(bytes),
    do: :erlang.float_to_binary(bytes / 1024, decimals: 1) <> " KB"

  @doc "\"from → to\" for a flash, with the difference."
  @spec size_change(non_neg_integer(), non_neg_integer()) :: String.t()
  def size_change(from, to) when from == to, do: "#{size(to)}, unchanged"

  def size_change(from, to) do
    sign = if to > from, do: "+", else: "-"
    "#{size(from)} to #{size(to)} (#{sign}#{size(abs(to - from))})"
  end

  ## Template helpers

  # A table of parts, each row with its size, its budget, its status and
  # its actions; the open row's text, editor or comparison below it.
  attr :id, :string, required: true
  attr :parts, :list, required: true
  attr :open, :any, default: nil
  attr :can_edit?, :boolean, required: true
  attr :editor, :any, default: nil
  attr :editor_form, :any, default: nil
  attr :editor_bytes, :integer, default: 0
  attr :editor_max, :any, default: nil
  attr :tools, :list, default: nil, doc: "the tools, listed under the tool list's row"
  attr :target, :any, required: true

  defp parts_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table id={@id} class="alternera-table alternera-table-plain text-sm">
        <thead>
          <tr>
            <th class="w-12">On</th>
            <th>Part</th>
            <th class="text-right">Size</th>
            <th class="text-right">Tokens (est.)</th>
            <th class="text-right">Budget</th>
            <th><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody>
          <%= for part <- @parts do %>
            <tr
              id={"context-part-#{dom_id(part.id)}"}
              data-status={part.status}
              data-enabled={to_string(part.enabled?)}
            >
              <td>
                <.item_switch part={part} can_edit?={@can_edit?} target={@target} />
              </td>
              <td>
                <span class={[not part.enabled? && "text-gray-500 dark:text-gray-400"]}>
                  {part.label}
                </span>
                <.alternera_badge
                  :if={not part.enabled?}
                  id={"context-part-off-#{dom_id(part.id)}"}
                  color="gray"
                  class="ml-1"
                >
                  Off
                </.alternera_badge>
                <.alternera_badge
                  :if={part.status == :modified}
                  id={"context-part-modified-#{dom_id(part.id)}"}
                  color="blue"
                  class="ml-1"
                >
                  Modified
                </.alternera_badge>
                <.alternera_badge
                  :if={part.status == :stale}
                  id={"context-part-stale-#{dom_id(part.id)}"}
                  color="orange"
                  class="ml-1"
                >
                  Modified, shipped text changed
                </.alternera_badge>
              </td>
              <.size_cells part={part} />
              <td class="text-right whitespace-nowrap">
                <.row_actions
                  part={part}
                  open={@open}
                  can_edit?={@can_edit?}
                  tools={@tools}
                  target={@target}
                />
              </td>
            </tr>
            <tr :if={open_kind(@open, part.id)} id={"context-part-open-#{dom_id(part.id)}"}>
              <%!-- max-w-0 keeps a long line inside the table's width, and
                    the box scrolls instead of growing the page. --%>
              <td colspan="6" class="pb-3 max-w-0">
                <%= case open_kind(@open, part.id) do %>
                  <% :text -> %>
                    <div class="max-h-96 overflow-y-auto">
                      <.code_block
                        id={"context-part-text-#{dom_id(part.id)}"}
                        label={part.label}
                        title="Copy text"
                        phx-no-format
                      >{part.text}</.code_block>
                    </div>
                  <% :edit -> %>
                    <.override_editor
                      part={part}
                      editor={@editor}
                      form={@editor_form}
                      bytes={@editor_bytes}
                      max={@editor_max}
                      target={@target}
                    />
                  <% :compare -> %>
                    <.comparison part={part} can_edit?={@can_edit?} target={@target} />
                  <% :tools -> %>
                    <div id="context-tools">
                      <p class="mb-2 text-xs text-gray-500 dark:text-gray-300">
                        Every tool a conversation here may use, with its whole definition's size against the one-tool budget. A description edited here is what every MCP client in this tenant reads: the sidebar's assistant, an external client and a local model alike.
                      </p>
                      <.parts_table
                        id="context-tools-table"
                        parts={@tools}
                        open={@open}
                        can_edit?={@can_edit?}
                        editor={@editor}
                        editor_form={@editor_form}
                        editor_bytes={@editor_bytes}
                        editor_max={@editor_max}
                        target={@target}
                      />
                    </div>
                <% end %>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  attr :part, :map, required: true
  attr :open, :any, required: true
  attr :can_edit?, :boolean, required: true
  attr :tools, :list, default: nil
  attr :target, :any, required: true

  defp row_actions(assigns) do
    ~H"""
    <div class="flex flex-wrap justify-end gap-x-3 gap-y-1">
      <button
        type="button"
        id={"context-part-toggle-#{dom_id(@part.id)}"}
        phx-click="toggle_part"
        phx-value-id={@part.id}
        phx-target={@target}
        aria-expanded={to_string(@open == {@part.id, :text})}
        class="text-xs text-blue-600 hover:underline dark:text-blue-400"
      >
        {if @open == {@part.id, :text}, do: "Hide", else: "Show"}
      </button>
      <button
        :if={@part.id == "compact_tools" and is_list(@tools)}
        type="button"
        id="context-tools-toggle"
        phx-click="toggle_tools"
        phx-target={@target}
        aria-expanded={to_string(open_kind(@open, @part.id) == :tools)}
        class="text-xs text-blue-600 hover:underline dark:text-blue-400"
      >
        {if open_kind(@open, @part.id) == :tools, do: "Hide tools", else: "Tools"}
      </button>
      <button
        :if={@can_edit? and is_binary(@part.part)}
        type="button"
        id={"context-part-edit-#{dom_id(@part.id)}"}
        phx-click="edit_part"
        phx-value-id={@part.id}
        phx-target={@target}
        class="text-xs text-blue-600 hover:underline dark:text-blue-400"
      >
        Edit
      </button>
      <button
        :if={@part.status in [:modified, :stale]}
        type="button"
        id={"context-part-compare-#{dom_id(@part.id)}"}
        phx-click="compare_part"
        phx-value-id={@part.id}
        phx-target={@target}
        aria-expanded={to_string(@open == {@part.id, :compare})}
        class="text-xs text-blue-600 hover:underline dark:text-blue-400"
      >
        {if @open == {@part.id, :compare}, do: "Hide comparison", else: "Compare"}
      </button>
      <button
        :if={@can_edit? and @part.status in [:modified, :stale]}
        type="button"
        id={"context-part-restore-#{dom_id(@part.id)}"}
        phx-click="restore_part"
        phx-value-id={@part.id}
        phx-target={@target}
        data-confirm={"Restore the shipped #{@part.label}? Your text (#{size(byte_size(@part.edited || ""))}) is deleted; the shipped text is #{size(byte_size(@part.shipped || ""))}."}
        class="text-xs text-orange-700 hover:underline dark:text-orange-400"
      >
        Restore
      </button>
    </div>
    """
  end

  # The editor of a part's text: a textarea with the live size against the
  # part's budget; Save asks first and says the size change.
  attr :part, :map, required: true
  attr :editor, :map, required: true
  attr :form, :any, required: true
  attr :bytes, :integer, required: true
  attr :max, :any, required: true
  attr :target, :any, required: true

  defp override_editor(assigns) do
    assigns = assign(assigns, :over?, is_integer(assigns.max) and assigns.bytes > assigns.max)

    ~H"""
    <.form
      for={@form}
      id="context-override-form"
      phx-change="validate_part"
      phx-submit="save_part"
      phx-target={@target}
      class="space-y-3"
    >
      <.callout :if={@editor.error} id="context-override-error" kind={:error}>
        {@editor.error}
      </.callout>
      <.callout :if={@part.id == "system_prompt"} id="context-override-placeholders" kind={:info}>
        The prompt is a template: {Enum.join(PageContext.placeholders(), ", ")} are filled in per conversation with the user's name, the line about the tenant's data-access level and the line about files. What the assistant may do is decided by its tools and your role, never by this text.
      </.callout>
      <.callout
        :if={String.starts_with?(@part.id, "tool:")}
        id="context-override-tool-note"
        kind={:info}
      >
        A tool's description is read by every MCP client in this tenant: the sidebar's assistant, an external client and a local model alike. The tool's input schema and what it does stay as shipped.
      </.callout>
      <div>
        <.input
          field={@form[:text]}
          type="textarea"
          label={"Your text for #{@part.label}"}
          rows="16"
          class="mt-2 block w-full font-mono text-xs"
        />
        <p
          id="context-override-count"
          class={[
            "mt-1 text-xs tabular-nums",
            if(@over?,
              do: "text-rose-600 dark:text-rose-400 font-medium",
              else: "text-gray-500 dark:text-gray-300"
            )
          ]}
        >
          {size(@bytes)} of {if is_integer(@max), do: size(@max), else: "no budget"}<span :if={@over?}>, {size(@bytes - @max)} over the budget</span>; ~{delimit(
            ContextReport.tokens(@bytes)
          )} tokens. Shipped: {size(byte_size(@part.shipped || ""))}.
        </p>
      </div>
      <div class="flex flex-wrap gap-2">
        <.alternera_button
          id="context-override-save"
          type="submit"
          variant="primary"
          size="sm"
          data-confirm={"Replace the shipped #{@part.label} with your text in this tenant? #{size(byte_size(@part.shipped || ""))} shipped, #{size(@bytes)} yours."}
        >
          Save
        </.alternera_button>
        <.alternera_button
          id="context-override-cancel"
          type="button"
          variant="secondary"
          size="sm"
          phx-click="cancel_edit"
          phx-target={@target}
        >
          Cancel
        </.alternera_button>
      </div>
    </.form>
    """
  end

  # The shipped text against the tenant's, as the Release compare draws a
  # text diff; a stale part says the shipped text changed and offers Keep.
  attr :part, :map, required: true
  attr :can_edit?, :boolean, required: true
  attr :target, :any, required: true

  defp comparison(assigns) do
    lines = DiffHelper.numbered_diff(assigns.part.shipped || "", assigns.part.edited || "")
    assigns = assign(assigns, :lines, lines)

    ~H"""
    <div id={"context-part-compare-view-#{dom_id(@part.id)}"} class="space-y-2">
      <.callout
        :if={@part.status == :stale}
        id={"context-part-stale-notice-#{dom_id(@part.id)}"}
        kind={:warning}
      >
        <:title>The shipped text changed since you edited this</:title>
        A release changed the shipped {@part.label}; your text still stands. Keep yours, or restore the shipped text and edit it again.
        <div :if={@can_edit?} class="mt-2 flex flex-wrap gap-2">
          <.alternera_button
            id={"context-part-keep-#{dom_id(@part.id)}"}
            type="button"
            variant="secondary"
            size="sm"
            phx-click="keep_part"
            phx-value-id={@part.id}
            phx-target={@target}
          >
            Keep my text
          </.alternera_button>
          <button
            id={"context-part-restore-stale-#{dom_id(@part.id)}"}
            type="button"
            phx-click="restore_part"
            phx-value-id={@part.id}
            phx-target={@target}
            data-confirm={"Restore the shipped #{@part.label}? Your text is deleted."}
            class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
          >
            Restore the shipped text
          </button>
        </div>
      </.callout>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Removed lines are the shipped text ({size(byte_size(@part.shipped || ""))}); added lines are this tenant's ({size(
          byte_size(@part.edited || "")
        )}).
      </p>
      <div class="rounded-md border border-gray-200 dark:border-gray-700 max-h-[32rem] overflow-y-auto">
        <p :if={@lines == []} class="p-2 text-xs text-gray-500 dark:text-gray-400">
          The two texts read the same.
        </p>
        <VersionDiff.diff_lines :if={@lines != []} lines={@lines} />
      </div>
    </div>
    """
  end

  # The on/off switch of a part the tenant may turn off; nothing for the
  # others. Only a tenant admin may flip it.
  attr :part, :map, required: true
  attr :can_edit?, :boolean, required: true
  attr :target, :any, required: true

  defp item_switch(assigns) do
    ~H"""
    <.switch_button
      :if={is_binary(@part.item)}
      id={"context-switch-#{dom_id(@part.id)}"}
      checked={@part.enabled?}
      phx-click="toggle_item"
      phx-value-item={@part.item}
      phx-target={@target}
      disabled={not @can_edit?}
      aria-label={"#{@part.label}: " <> if(@part.enabled?, do: "on", else: "off")}
      title={
        if(@part.enabled?,
          do: "On: the assistant gets this. Click to turn it off in this tenant.",
          else: "Off: the assistant does not get this. Click to turn it back on."
        )
      }
    />
    """
  end

  # A part's size, tokens and budget cells; a part over its budget says
  # so in words beside the colour.
  attr :part, :map, required: true

  defp size_cells(assigns) do
    assigns = assign(assigns, :over?, over_budget?(assigns.part))

    ~H"""
    <td
      id={"context-part-bytes-#{dom_id(@part.id)}"}
      title={"#{delimit(@part.bytes)} bytes"}
      class={[
        "text-right whitespace-nowrap tabular-nums",
        @over? && "text-orange-700 dark:text-orange-400 font-medium"
      ]}
    >
      {size(@part.bytes)}
    </td>
    <td class="text-right whitespace-nowrap tabular-nums text-gray-500 dark:text-gray-300">
      ~{delimit(tokens(@part.bytes))}
    </td>
    <td class="text-right whitespace-nowrap tabular-nums text-gray-500 dark:text-gray-300">
      <span :if={@part.budget} title={"#{delimit(@part.budget)} bytes"}>of {size(@part.budget)}</span>
      <.alternera_badge
        :if={@over?}
        id={"context-part-over-#{dom_id(@part.id)}"}
        color="orange"
        class="ml-1"
      >
        over budget
      </.alternera_badge>
    </td>
    """
  end

  # What the row `id` shows below itself: its own text, editor or
  # comparison; the tools table under the tool list's row while it, or one
  # of the tools in it, is open; nil for a closed row.
  defp open_kind({id, kind}, id), do: kind
  defp open_kind({"tool:" <> _name, _kind}, "compact_tools"), do: :tools
  defp open_kind(_open, _id), do: nil

  # A part's id as a DOM id: `guide:core` and `tool:<name>` hold a colon,
  # which a CSS selector (the copy button's) would read as a pseudo-class.
  defp dom_id(part_id), do: String.replace(part_id, ~r/[^A-Za-z0-9_-]/, "-")

  defp over_budget?(%{budget: budget, bytes: bytes}) when is_integer(budget), do: bytes > budget
  defp over_budget?(_part), do: false

  defp tokens(bytes), do: ContextReport.tokens(bytes)

  defp delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
