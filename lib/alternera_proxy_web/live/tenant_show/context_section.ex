defmodule AlterneraProxyWeb.TenantShow.ContextSection do
  @moduledoc """
  The tenant page's **Context** page, in its Assistant group: what the assistant gives a model
  to read in this tenant, part by part, with the bytes of each and an
  estimate in tokens (`AlterneraProxy.Mcp.ContextReport`), and the
  tenant's notes for the assistant.

  The report is measured as a model API backend sends it, with the compact
  tool list, for the current user and the tenant's data-access level. It
  builds the tool definitions, which takes a few hundred milliseconds, so
  it is built when the component first gets its tenant and again after the
  notes are saved, never on a render. Each row's **Show** renders that
  part's text; only the open part's text is in the page.

  **Notes** (`Assistant.TenantConfig`, `notes`) are added to the end of the
  system prompt in every conversation in the tenant
  (`PageContext.notes_block/1`). Tenant admins (and super admins with
  `:super_admin_bypass`) edit them in a form whose counter shows the bytes
  used of `TenantConfig.notes_max_bytes/0` and the tokens they add to every
  request; anyone else reads them. A save acts as the current user, whose
  policies are the authorization; a refusal is logged and shown under the
  field.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Mcp.ContextReport
  alias AlterneraProxy.Settings
  alias AlterneraProxyWeb.Plugs.McpNormalizeInput

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:report, nil)
     |> assign(:open_part, nil)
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
        |> assign(:open_part, nil)
        |> assign(:form_error, nil)
        |> assign_notes_form(notes || "", [])
        |> build_report()
      end

    {:ok, socket}
  end

  ## Events

  @impl true
  def handle_event("toggle_part", %{"id" => id}, socket) do
    open = if socket.assigns.open_part == id, do: nil, else: id
    {:noreply, assign(socket, :open_part, open)}
  end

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

          notify_parent({:success, "Notes saved"})

          {:noreply,
           socket
           |> assign(:notes, settings.notes)
           |> assign(:form_error, nil)
           |> assign_notes_form(settings.notes || "", [])
           |> build_report()}

        {:error, error} ->
          Logger.error(
            "[TenantShow.ContextSection] notes of tenant #{tenant_id} not saved for #{user.id}: #{inspect(error)}"
          )

          {field_errors, other} = split_errors(error)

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
  end

  ## The notes form

  defp assign_notes_form(socket, text, errors) do
    trimmed = String.trim(text)

    socket
    |> assign(:notes_form, to_form(%{"text" => text}, as: :notes, errors: errors))
    |> assign(:notes_bytes, byte_size(trimmed))
    |> assign(:notes_tokens, ContextReport.tokens(byte_size(PageContext.notes_block(text))))
  end

  # The notes field's error under the field, and one sentence for the rest
  # (a denial, a settings row that could not be read).
  defp split_errors(%Ash.Error.Invalid{errors: errors}) do
    {fields, rest} =
      Enum.split_with(errors, fn
        %{field: :notes} -> true
        %{fields: [:notes | _]} -> true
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

  defp split_errors(:not_read), do: {[], "The tenant's assistant settings could not be read"}
  defp split_errors(error), do: {[], ErrorMessage.human(error)}

  ## Authorization

  defp can_edit?(user, tenant_admin?) do
    tenant_admin? or
      (user.is_super_admin == true and
         AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass))
  end

  defp notify_parent(msg), do: send(self(), {:context_section_notify, msg})

  ## Template helpers

  # A table of parts, each row with its size, its budget and a Show button
  # that opens its text in a row below it.
  attr :id, :string, required: true
  attr :parts, :list, required: true
  attr :open_part, :string, default: nil
  attr :target, :any, required: true

  defp parts_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table id={@id} class="alternera-table alternera-table-plain text-sm">
        <thead>
          <tr>
            <th>Part</th>
            <th class="text-right">Bytes</th>
            <th class="text-right">Tokens</th>
            <th class="text-right">Budget</th>
            <th><span class="sr-only">Text</span></th>
          </tr>
        </thead>
        <tbody>
          <%= for part <- @parts do %>
            <tr id={"context-part-#{dom_id(part.id)}"}>
              <td>{part.label}</td>
              <.size_cells part={part} />
              <td class="text-right whitespace-nowrap">
                <button
                  type="button"
                  id={"context-part-toggle-#{dom_id(part.id)}"}
                  phx-click="toggle_part"
                  phx-value-id={part.id}
                  phx-target={@target}
                  aria-expanded={to_string(@open_part == part.id)}
                  class="text-xs text-blue-600 hover:underline dark:text-blue-400"
                >
                  {if @open_part == part.id, do: "Hide", else: "Show"}
                </button>
              </td>
            </tr>
            <tr :if={@open_part == part.id} id={"context-part-open-#{dom_id(part.id)}"}>
              <%!-- max-w-0 keeps a long line inside the table's width, and
                    the box scrolls instead of growing the page. --%>
              <td colspan="5" class="pb-3 max-w-0">
                <div class="max-h-96 overflow-y-auto">
                  <.code_block
                    id={"context-part-text-#{dom_id(part.id)}"}
                    label={part.label}
                    title="Copy text"
                    phx-no-format
                  >{part.text}</.code_block>
                </div>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  # A part's bytes, tokens and budget cells; a part over its budget says
  # so in words beside the colour.
  attr :part, :map, required: true

  defp size_cells(assigns) do
    assigns = assign(assigns, :over?, over_budget?(assigns.part))

    ~H"""
    <td
      id={"context-part-bytes-#{dom_id(@part.id)}"}
      class={[
        "text-right whitespace-nowrap tabular-nums",
        @over? && "text-orange-700 dark:text-orange-400 font-medium"
      ]}
    >
      {delimit(@part.bytes)}
    </td>
    <td class="text-right whitespace-nowrap tabular-nums text-gray-500 dark:text-gray-300">
      ~{delimit(tokens(@part.bytes))}
    </td>
    <td class="text-right whitespace-nowrap tabular-nums text-gray-500 dark:text-gray-300">
      <span :if={@part.budget}>of {delimit(@part.budget)}</span>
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

  # A part's id as a DOM id: `guide:core` and `recipe:<slug>` hold a colon,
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
