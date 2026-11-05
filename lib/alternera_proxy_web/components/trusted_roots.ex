defmodule AlterneraProxyWeb.Components.TrustedRoots do
  @moduledoc """
  The pieces the installation's trusted roots tab
  (`AlterneraProxyWeb.Admin.TrustedRootsTab`) and a tenant's own section
  (`AlterneraProxyWeb.TenantShow.TrustedRootsSection`) share: the
  fingerprint cell, the expiry cell, the blocklist form and the blocklist
  table. The events are the caller's, named by attribute, and sent to
  `target`.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxyWeb.Components.InputField, only: [input: 1]
  import AlterneraProxyWeb.Components.CopyButton

  @doc "A SHA-256 fingerprint, shortened, with the whole one in a copy button and a tooltip."
  attr :id, :string, required: true
  attr :fingerprint, :string, required: true

  def fingerprint(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1">
      <code class="font-mono text-xs text-gray-600 dark:text-gray-300" title={@fingerprint}>
        {String.slice(@fingerprint, 0, 16)}…
      </code>
      <.copy_button id={@id} text={@fingerprint} size={:sm} title="Copy SHA-256 fingerprint" />
    </span>
    """
  end

  @doc "A certificate's expiry date, marked when it has passed."
  attr :at, :any, required: true

  def expiry(assigns) do
    assigns = assign(assigns, :expired?, expired?(assigns.at))

    ~H"""
    <span :if={is_nil(@at)} class="text-gray-400">—</span>
    <span :if={@at && !@expired?} class="whitespace-nowrap">{Calendar.strftime(@at, "%Y-%m-%d")}</span>
    <span :if={@at && @expired?} class="alternera-pill alternera-pill-orange whitespace-nowrap">
      Expired {Calendar.strftime(@at, "%Y-%m-%d")}
    </span>
    """
  end

  defp expired?(nil), do: false
  defp expired?(at), do: DateTime.compare(at, DateTime.utc_now()) == :lt

  @doc """
  The form that adds a certificate to a blocklist: a PEM certificate or a
  SHA-256 fingerprint, an optional name and a note (`block_form/0`).
  Submits `submit` to `target`; `error` is shown under the fields. Every
  edit sends `change`, whose handler assigns `block_form/1` of the params:
  without it the server's form never changes, and the reset after a block
  sends the browser nothing, leaving the pasted certificate in place.
  """
  attr :id, :string, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :submit, :string, required: true
  attr :change, :string, required: true
  attr :target, :any, required: true
  attr :error, :string, default: nil

  def blocklist_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-change={@change}
      phx-submit={@submit}
      phx-target={@target}
      class="space-y-3 max-w-3xl"
    >
      <.input
        field={@form[:certificate]}
        id={"#{@id}-certificate"}
        type="textarea"
        rows="4"
        label="Certificate or SHA-256 fingerprint"
        class="mt-1 block w-full font-mono text-xs"
        placeholder="-----BEGIN CERTIFICATE----- … or 3A:5F:…"
        autocomplete="off"
      />
      <div class="grid gap-3 sm:grid-cols-2">
        <.input
          field={@form[:label]}
          id={"#{@id}-label"}
          type="text"
          label="Name (optional)"
          maxlength="255"
          placeholder="Taken from the certificate when left blank"
        />
        <.input
          field={@form[:note]}
          id={"#{@id}-note"}
          type="text"
          label="Why (optional)"
          maxlength="500"
          placeholder="Compromised intermediate, incident 1234"
        />
      </div>
      <p :if={@error} id={"#{@id}-error"} class="text-sm text-red-600 dark:text-red-400">{@error}</p>
      <div class="flex justify-end">
        <button type="submit" id={"#{@id}-submit"} class="alternera-btn alternera-btn-danger">
          <.icon name="hero-no-symbol" class="w-4 h-4" /> Block certificate
        </button>
      </div>
    </.form>
    """
  end

  @doc "An empty blocklist form."
  @spec block_form(map()) :: Phoenix.HTML.Form.t()
  def block_form(params \\ %{}), do: to_form(params, as: :block)

  @doc "A blocklist: each entry with its name, fingerprint, why, who and when, and an Unblock button."
  attr :id, :string, required: true
  attr :entries, :list, required: true
  attr :unblock, :string, required: true
  attr :target, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :read_only, :boolean, default: false
  attr :empty, :string, default: "Nothing is blocked."

  def blocklist_table(assigns) do
    ~H"""
    <p :if={@entries == []} id={"#{@id}-empty"} class="text-sm text-gray-500 dark:text-gray-400">
      {@empty}
    </p>
    <div :if={@entries != []} class="overflow-x-auto">
      <table id={@id} class="alternera-table alternera-table-compact text-sm">
        <thead>
          <tr>
            <th>Certificate</th>
            <th>SHA-256</th>
            <th>Why</th>
            <th>Blocked</th>
            <th :if={!@read_only}><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody>
          <tr :for={entry <- @entries} id={"#{@id}-#{entry.id}"}>
            <td>
              <div class="font-medium text-gray-900 dark:text-white">{entry.label}</div>
              <div :if={entry.subject} class="text-xs text-gray-500 dark:text-gray-400 break-all">
                {entry.subject}
              </div>
            </td>
            <td>
              <.fingerprint id={"#{@id}-fp-#{entry.id}"} fingerprint={entry.fingerprint_sha256} />
            </td>
            <td class="text-gray-700 dark:text-gray-300">{entry.note || "—"}</td>
            <td class="whitespace-nowrap text-xs text-gray-500 dark:text-gray-400">
              {format_time(entry.inserted_at, @timezone)}
              <div :if={entry.created_by}>by {entry.created_by}</div>
            </td>
            <td :if={!@read_only} class="text-right">
              <button
                type="button"
                id={"#{@id}-unblock-#{entry.id}"}
                phx-click={@unblock}
                phx-value-id={entry.id}
                phx-target={@target}
                class="alternera-btn alternera-btn-xs alternera-btn-outline"
              >
                Unblock
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc "A UTC time as `YYYY-MM-DD HH:MM` in `timezone`."
  @spec format_time(DateTime.t() | nil, String.t()) :: String.t()
  def format_time(nil, _timezone), do: "—"

  def format_time(%DateTime{} = at, timezone) do
    case DateTime.shift_zone(at, timezone) do
      {:ok, local} -> Calendar.strftime(local, "%Y-%m-%d %H:%M")
      {:error, _} -> Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
    end
  end

  def format_time(%NaiveDateTime{} = at, timezone),
    do: format_time(DateTime.from_naive!(at, "Etc/UTC"), timezone)

  @doc """
  Reads the blocklist form's params into what `TrustStore.block/1` and
  `TrustStore.tenant_distrust/2` take: a pasted PEM goes as `:pem`,
  anything else as `:fingerprint`.
  """
  @spec block_params(map(), String.t() | nil) :: map()
  def block_params(params, created_by) do
    text = String.trim(params["certificate"] || "")

    source =
      if String.contains?(text, "-----BEGIN"), do: %{pem: text}, else: %{fingerprint: text}

    Map.merge(source, %{label: params["label"], note: params["note"], created_by: created_by})
  end
end
