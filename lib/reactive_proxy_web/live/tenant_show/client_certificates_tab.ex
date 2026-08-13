defmodule ReactiveProxyWeb.TenantShow.ClientCertificatesTab do
  @moduledoc """
  LiveComponent for managing upstream mTLS client certificates in the
  tenant page (028-upstream-mtls-client, T024). Distinct from the MITM CA
  tab (`CertificatesTab`), the upstream trust store (`SslVerificationTab`)
  and the reverse-proxy `ServerCertificatesTab`: these are the client
  identities the PROXY presents to OUTBOUND upstream servers whose host
  matches one of the certificate's `host_patterns`.

  The private key (and its optional password) crosses the UI exactly once,
  as write-only uncontrolled form fields — decryption, validation, and
  Vault encryption happen inside the resource create
  (`ReactiveProxy.SSL.Changes.ValidateClientCertificate`), so this
  component never touches key material after submit and never renders it
  back out. Only derived metadata (subject, fingerprint, validity window,
  host patterns, active state) is displayed.

  Create failures are typed Splode errors (`ReactiveProxy.SSL.Errors.*`
  — InvalidPem, PemRequired, PasswordRequired, WrongPassword,
  UnsupportedKeyEncryption, KeyMismatch, CertificateExpired, BrokenChain,
  InvalidHostPattern); each carries a distinct, user-actionable
  `Exception.message/1` which is surfaced verbatim as the inline form
  error.

  Certificate/key material is immutable after create — rotation is
  upload-new + delete-old. Expiry does NOT auto-deactivate (upstream is
  the authority); it only drives the badge and expiry notifications,
  which deep-link here via `?tenants_tab=client_certificates`.
  """

  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.SSL.UpstreamClientCertificate

  @expiry_warning_days 30

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:certificates_by_id, %{})
      |> assign(:certificate_count, 0)
      |> assign(:show_certificate_modal, false)
      |> assign(:certificate_form, default_certificate_form())
      |> assign(:certificate_form_error, nil)
      |> assign(:list_error, nil)
      |> stream(:certificates, [])

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket = assign(socket, :current_user, current_user)

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> reload_certificates()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_upload_certificate_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_certificate_modal, true)
      |> assign(:certificate_form, default_certificate_form())
      |> assign(:certificate_form_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_certificate_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_certificate_modal, false)
     |> assign(:certificate_form, default_certificate_form())
     |> assign(:certificate_form_error, nil)}
  end

  def handle_event("update_certificate_form", %{"client_certificate_form" => params}, socket) do
    # Never retain key material or its password in the LiveView process
    # state: both are uncontrolled fields (phx-update="ignore") and are
    # read only from the submit params in "save_certificate". Dropping
    # them here keeps plaintext secrets out of socket assigns for the
    # life of the modal.
    retained = params |> Map.delete("key_pem") |> Map.delete("key_password")
    {:noreply, assign(socket, :certificate_form, retained)}
  end

  def handle_event("save_certificate", %{"client_certificate_form" => params}, socket) do
    tenant_id = socket.assigns.tenant_id

    attrs = %{
      name: params["name"],
      description: blank_to_nil(params["description"]),
      cert_pem: params["cert_pem"],
      chain_pem: blank_to_nil(params["chain_pem"]),
      key_pem: params["key_pem"],
      key_password: blank_to_nil(params["key_password"]),
      host_patterns: parse_host_patterns(params["host_patterns"])
    }

    case UpstreamClientCertificate
         |> Ash.Changeset.for_create(:create, attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.create() do
      {:ok, _cert} ->
        # Key material is intentionally discarded here: the form is reset
        # so neither the key, its password, nor the certificate body is
        # ever echoed back.
        socket =
          socket
          |> assign(:show_certificate_modal, false)
          |> assign(:certificate_form, default_certificate_form())
          |> assign(:certificate_form_error, nil)
          |> reload_certificates()

        notify_parent({:success, "Client certificate uploaded"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Failed to upload upstream client certificate for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :certificate_form_error, format_ash_error(error))}
    end
  end

  def handle_event("deactivate_certificate", %{"id" => id}, socket) do
    toggle_active(socket, id, :deactivate, "deactivated")
  end

  def handle_event("activate_certificate", %{"id" => id}, socket) do
    toggle_active(socket, id, :activate, "activated")
  end

  def handle_event("delete_certificate", %{"id" => id}, socket) do
    case Map.get(socket.assigns.certificates_by_id, id) do
      nil ->
        Logger.warning("Upstream client certificate not found for delete: #{id}")
        notify_parent({:error, "Client certificate not found"})
        {:noreply, socket}

      cert ->
        case Ash.destroy(cert,
               tenant: socket.assigns.tenant_id,
               actor: socket.assigns.current_user
             ) do
          :ok ->
            socket = socket |> assign(:list_error, nil) |> reload_certificates()
            notify_parent({:success, "Client certificate deleted"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete upstream client certificate #{id}: #{inspect(error)}")

            {:noreply, assign(socket, :list_error, format_ash_error(error))}
        end
    end
  end

  # Render helpers (public so the .heex template can call them)

  @doc """
  Expiry presentation for a certificate's `valid_until`: `{color, label}`
  for a `reactive_badge`. Red "Expired" when `valid_until` is in the past
  (expiry never auto-deactivates — upstream is the authority), yellow when
  expiring within #{@expiry_warning_days} days, green otherwise.
  """
  def expiry_badge(nil), do: {"gray", "No expiry"}

  def expiry_badge(%DateTime{} = valid_until) do
    now = DateTime.utc_now()

    cond do
      DateTime.compare(valid_until, now) == :lt ->
        {"red", "Expired"}

      DateTime.diff(valid_until, now, :day) < @expiry_warning_days ->
        {"yellow", "Expires in #{DateTime.diff(valid_until, now, :day)} days"}

      true ->
        {"green", "Valid"}
    end
  end

  @doc "Active-state presentation: `{color, label}` for a `reactive_badge`."
  def active_badge(true), do: {"green", "Active"}
  def active_badge(false), do: {"gray", "Inactive"}

  def format_date(nil), do: "—"
  def format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d")

  def truncated_fingerprint(nil), do: "—"

  def truncated_fingerprint(fingerprint) do
    if String.length(fingerprint) > 16 do
      String.slice(fingerprint, 0, 16) <> "…"
    else
      fingerprint
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:client_certificates_tab_notify, msg})
  end

  defp toggle_active(socket, id, action, past_tense) do
    case Map.get(socket.assigns.certificates_by_id, id) do
      nil ->
        Logger.warning("Upstream client certificate not found for #{action}: #{id}")
        notify_parent({:error, "Client certificate not found"})
        {:noreply, socket}

      cert ->
        case cert
             |> Ash.Changeset.for_update(action, %{},
               tenant: socket.assigns.tenant_id,
               actor: socket.assigns.current_user
             )
             |> Ash.update() do
          {:ok, _updated} ->
            socket = socket |> assign(:list_error, nil) |> reload_certificates()
            notify_parent({:success, "Client certificate #{past_tense}"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error(
              "Failed to #{action} upstream client certificate #{id}: #{inspect(error)}"
            )

            {:noreply, assign(socket, :list_error, format_ash_error(error))}
        end
    end
  end

  defp reload_certificates(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    certificates =
      case Ash.read(UpstreamClientCertificate |> Ash.Query.sort(inserted_at: :asc),
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, certs} ->
          certs

        {:error, error} ->
          Logger.error(
            "Failed to load upstream client certificates for tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:certificates_by_id, Map.new(certificates, &{&1.id, &1}))
    |> assign(:certificate_count, length(certificates))
    |> stream(:certificates, certificates, reset: true)
  end

  defp default_certificate_form do
    %{
      "name" => "",
      "description" => "",
      "cert_pem" => "",
      "chain_pem" => "",
      "host_patterns" => ""
    }
  end

  # One pattern per line, same shape as the reverse-sites hostnames
  # textarea. An empty result is passed through so the resource's
  # ValidHostPatterns validation produces the InvalidHostPattern error.
  defp parse_host_patterns(nil), do: []

  defp parse_host_patterns(raw) do
    raw
    |> String.split(~r/[\r\n]+/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp format_ash_error(%Ash.Error.Forbidden{} = error) do
    case error.errors do
      [_ | _] = errors -> Enum.map_join(errors, ", ", &error_message/1)
      _ -> "You don't have permission to perform this action"
    end
  end

  defp format_ash_error(%Ash.Error.Invalid{} = error) do
    Enum.map_join(error.errors, ", ", &error_message/1)
  end

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: inspect(error)

  # The nine typed create errors (ReactiveProxy.SSL.Errors.*) each carry a
  # distinct, user-actionable Exception.message — surface it verbatim.
  defp error_message(err) when is_exception(err) do
    message = Exception.message(err)

    case err do
      %{field: field} when not is_nil(field) -> "#{field}: #{message}"
      _ -> message
    end
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(err), do: inspect(err)
end
