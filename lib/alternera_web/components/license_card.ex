defmodule AlterneraWeb.Components.LicenseCard do
  @moduledoc """
  The licence card: the standing of the stored key
  (`Alternera.Licensing.status/0`) plus the form that verifies, saves and
  removes a key. One function component rendered by the tenant page's
  Configuration tab and the admin panel's License tab; the first-run setup
  page has its own smaller form and only shares the wording helpers.

  Plain function components rather than a LiveComponent: the events go to the
  enclosing LiveView, which delegates every `"license_" <> _` event to
  `handle_event/3` here. `assign_license_card/1` seeds the assigns at mount
  and `refresh_license_status/1` recomputes the status on every navigation, so
  a mid-run expiry shows on the next `handle_params/3` without a restart.

  After a successful save or remove the enclosing page navigates to its own
  `current_uri`: `Licensing.pro?/0` has changed, and every feature gate on
  the page was evaluated at mount, so a fresh mount is the honest way to
  redraw it.

  `Workers.LicenseExpiryChecker` links its notifications to
  `/admin?admin_tab=license` and `/tenants/:id?tenants_tab=overview`, so both
  tab ids are part of that contract.

  The card exists only in the licensable edition: `refresh_license_status/1`
  also assigns `pro_edition`, and both hosts render nothing of it — no
  card, no License tab — when that is false, since the Free edition holds
  no key and `Licensing.install_key/1` would refuse one anyway.
  """

  use AlterneraWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]

  alias Alternera.Licensing
  alias Alternera.Licensing.License

  @apply_note "A saved key applies immediately here and within a minute on other instances " <>
                "sharing this database. Metrics collection, resource packages and the secure " <>
                "relay start at boot, so enabling those needs one restart."

  @doc "The wording every card shows about when a saved key takes effect."
  @spec apply_note() :: String.t()
  def apply_note, do: @apply_note

  ## Assigns and events shared by the enclosing LiveViews

  @doc "Seeds the card's assigns: current status, `pro?`, an empty key and no check result."
  @spec assign_license_card(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_license_card(socket) do
    socket
    |> refresh_license_status()
    |> assign(:license_key, "")
    |> assign(:license_check, nil)
  end

  @doc "Recomputes the status assigns. A persistent_term read plus a `Date.diff`: cheap enough per navigation."
  @spec refresh_license_status(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_license_status(socket) do
    socket
    |> assign(:license_status, Licensing.status())
    |> assign(:license_pro, Licensing.pro?())
    |> assign(:pro_edition, Licensing.pro_edition?())
  end

  @doc """
  Handles the card's events for the enclosing LiveView. The page passes them
  through unchanged; `socket.assigns.current_uri` is where it lands after a
  successful save or remove.
  """
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("license_key_change", params, socket) do
    {:noreply,
     socket
     |> assign(:license_key, key_param(params, socket))
     |> assign(:license_check, nil)}
  end

  def handle_event("license_verify", _params, socket) do
    {:noreply, assign(socket, :license_check, check(socket.assigns.license_key))}
  end

  def handle_event("license_save", params, socket) do
    key = key_param(params, socket)

    case String.trim(key) do
      "" ->
        {:noreply, assign(socket, :license_check, {:error, :blank})}

      trimmed ->
        case Licensing.install_key(trimmed) do
          {:ok, license} ->
            {:noreply,
             socket
             |> put_flash(:info, saved_message(license))
             |> push_navigate(to: socket.assigns.current_uri)}

          {:error, reason} ->
            {:noreply,
             socket
             |> assign(:license_key, key)
             |> assign(:license_check, {:error, reason})
             |> put_flash(:error, "License key " <> Licensing.describe_error(reason))}
        end
    end
  end

  def handle_event("license_remove", _params, socket) do
    case Licensing.remove_key() do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "License removed. This installation now runs in Free mode.")
         |> push_navigate(to: socket.assigns.current_uri)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "License key " <> Licensing.describe_error(reason))}
    end
  end

  defp key_param(%{"license" => %{"key" => key}}, _socket) when is_binary(key), do: key
  defp key_param(_params, socket), do: socket.assigns.license_key

  defp check(key) do
    case String.trim(key) do
      "" -> {:error, :blank}
      trimmed -> Licensing.verify(trimmed)
    end
  end

  @doc "The flash after a key is saved: who it licenses and until when."
  @spec saved_message(License.t()) :: String.t()
  def saved_message(%License{} = license) do
    "License saved: licensed to #{license.name} until #{Date.to_string(license.expires)}."
  end

  @doc "Wording for a failed verify or save; `:blank` is the card's own empty-textarea case."
  @spec problem(term()) :: String.t()
  def problem(:blank), do: "Paste a license key first."
  def problem(reason), do: "This key " <> Licensing.describe_error(reason) <> "."

  ## Rendering

  attr :id, :string, default: "license-card"
  attr :status, :map, required: true, doc: "`Alternera.Licensing.status/0`"
  attr :pro, :boolean, required: true, doc: "`Alternera.Licensing.pro?/0` at render time"
  attr :key, :string, required: true, doc: "the textarea's current contents"

  attr :check, :any,
    default: nil,
    doc: "result of the last Verify or failed Save: nil, `{:ok, license}` or `{:error, reason}`"

  attr :can_manage, :boolean,
    default: true,
    doc: "renders the key form and the Remove button; the status is shown regardless"

  slot :help, doc: "a help link, shown in the header beside the title"

  def license_card(assigns) do
    ~H"""
    <div
      id={@id}
      data-palette-section="License"
      class="alternera-card overflow-hidden"
    >
      <div class="px-6 py-4 border-b border-gray-200 dark:border-gray-700">
        <div class="flex items-center justify-between gap-4">
          <h2 class="text-lg font-semibold text-gray-900 dark:text-white">License</h2>
          <div class="flex items-center gap-2">
            <.alternera_badge
              id="license-state"
              variant="pill"
              color={state_color(@status.state)}
              data-state={@status.state}
            >
              {state_label(@status.state)}
            </.alternera_badge>
            {render_slot(@help)}
          </div>
        </div>
      </div>

      <div class="px-6 py-4 space-y-4 text-sm text-gray-700 dark:text-gray-300">
        <.license_details
          :if={@status.license}
          prefix="license"
          license={@status.license}
          days_left={@status.days_left}
        />

        <p :if={@status.state == :grace} id="license-grace-note">
          The key expired on {Date.to_string(@status.license.expires)}. Licensed features stay on
          for {grace_remaining(@status.grace_days_left)} more; save a renewed key before then to avoid
          an outage.
        </p>

        <p :if={@status.state == :expired} id="license-expired-note">
          The key and its {License.grace_days()}-day grace period have both passed, so this
          installation runs in Free mode until a renewed key is saved.
        </p>

        <div :if={@status.state == :invalid} id="license-invalid-note" class="space-y-2">
          <p class="text-red-700 dark:text-red-300">
            The stored key was rejected: it {Licensing.describe_error(@status.reason)}.
          </p>
          <p>Licensed features are off. Save a corrected key, or remove this one.</p>
        </div>

        <div :if={@status.state == :configured} id="license-none-note" class="space-y-2">
          <p id="license-config-licensed">
            This installation runs licensed through configuration: every feature is on without
            a key.
          </p>
        </div>

        <div :if={@status.state == :none} id="license-none-note" class="space-y-2">
          <p id="license-free-mode">This installation runs in Free mode.</p>
          <p>Paste a license key below to enable licensed features.</p>
        </div>

        <.license_form
          :if={@can_manage}
          key={@key}
          check={@check}
          stored?={@status.state not in [:none, :configured]}
        />

        <p id="license-apply-note" class="text-xs text-gray-500 dark:text-gray-400">
          {apply_note()}
        </p>
      </div>
    </div>
    """
  end

  attr :key, :string, required: true
  attr :check, :any, required: true
  attr :stored?, :boolean, required: true

  defp license_form(assigns) do
    ~H"""
    <form
      id="license-form"
      phx-change="license_key_change"
      phx-submit="license_save"
      class="space-y-3 border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <div>
        <label
          for="license-key"
          class="block text-sm font-medium text-gray-900 dark:text-white mb-1"
        >
          License key
        </label>
        <textarea
          id="license-key"
          name="license[key]"
          rows="3"
          spellcheck="false"
          autocomplete="off"
          placeholder="RPL1-…"
          class="alternera-input w-full font-mono text-xs"
        >{@key}</textarea>
      </div>

      <.check_result :if={@check} check={@check} />

      <div class="flex flex-wrap items-center gap-2">
        <.alternera_button
          id="license-verify"
          variant="secondary"
          size="sm"
          phx-click="license_verify"
        >
          Verify
        </.alternera_button>
        <.alternera_button id="license-save" type="submit" variant="primary" size="sm">
          Save license
        </.alternera_button>
        <.alternera_button
          :if={@stored?}
          id="license-remove"
          variant="danger"
          size="sm"
          class="ml-auto"
          phx-click="license_remove"
          data-confirm="Remove the stored license key? Licensed features switch off at once on every instance."
        >
          Remove license
        </.alternera_button>
      </div>
    </form>
    """
  end

  attr :check, :any, required: true

  defp check_result(%{check: {:ok, license}} = assigns) do
    assigns =
      assigns
      |> assign(:license, license)
      |> assign(:days_left, License.days_left(license, Date.utc_today()))

    ~H"""
    <.callout id="license-check" data-result="ok" kind={:success} size={:sm}>
      <div class="space-y-2">
        <p>
          This key verifies. It is not saved until you click Save license.
        </p>
        <.license_details prefix="license-check" license={@license} days_left={@days_left} />
      </div>
    </.callout>
    """
  end

  defp check_result(%{check: {:error, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <.callout id="license-check" data-result="error" kind={:error} size={:sm}>
      {problem(@reason)}
    </.callout>
    """
  end

  attr :prefix, :string,
    required: true,
    doc: "DOM id prefix: `<prefix>-details`, `<prefix>-name`, …"

  attr :license, License, required: true
  attr :days_left, :integer, required: true

  defp license_details(assigns) do
    ~H"""
    <dl
      id={"#{@prefix}-details"}
      class="grid grid-cols-1 sm:grid-cols-[max-content_1fr] gap-x-6 gap-y-2"
    >
      <dt class="font-medium text-gray-900 dark:text-white">Licensee</dt>
      <dd id={"#{@prefix}-name"}>{@license.name}</dd>

      <dt class="font-medium text-gray-900 dark:text-white">Key id</dt>
      <dd id={"#{@prefix}-id"} class="font-mono text-xs self-center">{@license.id}</dd>

      <dt class="font-medium text-gray-900 dark:text-white">Issued</dt>
      <dd id={"#{@prefix}-issued"}>{format_date(@license.issued)}</dd>

      <dt class="font-medium text-gray-900 dark:text-white">Expires</dt>
      <dd id={"#{@prefix}-expires"}>
        {Date.to_string(@license.expires)} ({expiry_note(@days_left)})
      </dd>

      <dt class="font-medium text-gray-900 dark:text-white">Scope</dt>
      <dd id={"#{@prefix}-scope"}>{scope(@license)}</dd>
    </dl>
    """
  end

  @doc "The licence state in a few words, as the card's badge says it."
  @spec state_label(atom()) :: String.t()
  def state_label(:none), do: "Free mode"
  def state_label(:configured), do: "Licensed by configuration"
  def state_label(:valid), do: "Licensed"
  def state_label(:expiring), do: "Expiring"
  def state_label(:grace), do: "In grace period"
  def state_label(:expired), do: "Expired"
  def state_label(:invalid), do: "Key rejected"

  defp state_color(:none), do: "gray"
  defp state_color(:configured), do: "green"
  defp state_color(:valid), do: "green"
  defp state_color(:expiring), do: "yellow"
  defp state_color(:grace), do: "amber"
  defp state_color(:expired), do: "red"
  defp state_color(:invalid), do: "red"

  defp format_date(nil), do: "—"
  defp format_date(%Date{} = date), do: Date.to_string(date)

  defp expiry_note(0), do: "expires today"
  defp expiry_note(days) when days > 0, do: "#{days_phrase(days)} left"
  defp expiry_note(days), do: "expired #{days_phrase(-days)} ago"

  defp grace_remaining(grace_days_left), do: days_phrase(grace_days_left)

  defp days_phrase(n), do: "#{n} #{plural(n, "day")}"

  @doc "The features a key licenses, as the card and the setup page word it."
  @spec scope(License.t()) :: String.t()
  def scope(%License{} = license) do
    # The two phrases start a sentence on the card; feature names stay as
    # they are spelt.
    case Licensing.scope(license) do
      "all features" -> "All features"
      "no licensed features" -> "No licensed features"
      names -> names
    end
  end

  defp plural(1, word), do: word
  defp plural(_, word), do: word <> "s"
end
