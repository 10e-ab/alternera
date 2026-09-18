defmodule ReactiveProxyWeb.TenantShow.ServerCertificatesTab do
  @moduledoc """
  LiveComponent for managing reverse-proxy server certificates in the tenant
  page (026-reverse-proxy-support, T031). Distinct from the MITM CA tab
  (`CertificatesTab`): these are the TLS server certificates a reverse site
  presents to inbound clients.

  Rendered as a section of the Reverse Sites tab (below `ReverseSitesTab`),
  not as a tab of its own — a server certificate is only ever useful attached
  to a site. The license notice for `:reverse_proxy` is rendered once, by
  `ReverseSitesTab`; on every successful write here the parent LiveView
  `send_update`s that component so the site form's certificate dropdown stays
  in sync.

  The private key crosses the UI exactly once, as the write-only `key_pem`
  textarea — encryption happens inside the resource change
  (`ValidateAndDeriveCertificateMetadata`), so this component never touches
  Vault and never renders key or certificate PEM material back out. Only
  derived metadata (subjects, validity window, fingerprint) is displayed.

  Certificates come from one of two sources (`source`): `:uploaded` material,
  or `:tenant_ca` — minted here from the tenant's own CA via the
  `:generate_from_tenant_ca` action. A tenant-CA-signed certificate is only
  trusted by clients that already trust that CA, so public hostnames still
  need an upload; the generate form states this inline.

  License gating (FR-030): while the `:reverse_proxy` licensed feature is off
  the parent renders this section only if the tenant still holds server
  certificates or reverse sites — they block deleting the tenant — and then
  in a delete-only mode (`@licensed == false`): the list and its delete
  buttons. Upload and generate check the gate themselves, so neither a stale
  page nor a hand-sent event can add a certificate after the licence lapses.
  The in-use rule is unchanged: a certificate a site still references cannot
  be deleted, and without the licence the site cannot be edited, so the site
  goes first.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.Live.TenantShow.CertificateTabHelpers
  require Logger

  alias ReactiveProxy.SSL.ServerCertificate
  alias ReactiveProxy.SSL.TenantCertificate
  alias ReactiveProxyWeb.Live.Shared.Pagination

  @expiry_warning_days 30
  @default_validity_days 365

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:certificates_by_id, %{})
      |> assign(:certificate_count, 0)
      |> assign(:show_certificate_modal, false)
      |> assign(:certificate_form, default_certificate_form())
      |> assign(:certificate_form_error, nil)
      |> assign(:show_generate_modal, false)
      |> assign(:generate_form, default_generate_form())
      |> assign(:generate_form_error, nil)
      |> assign(:tenant_ca_available, false)
      |> assign(:list_error, nil)
      |> assign(:all_certificates, [])
      |> Pagination.assign_page(:certificates, [], 1)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:licensed, ReactiveProxy.Licensing.feature_enabled?(:reverse_proxy))

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:tenant_ca_available, tenant_ca_available?(tenant.id))
        |> reload_certificates()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("certificates_page", %{"page" => page}, socket) do
    {:noreply,
     Pagination.assign_page(
       socket,
       :certificates,
       socket.assigns.all_certificates,
       Pagination.parse_page(page)
     )}
  end

  def handle_event("show_upload_certificate_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_certificate_modal, true)
        |> assign(:certificate_form, default_certificate_form())
        |> assign(:certificate_form_error, nil)

      {:noreply, socket}
    end)
  end

  def handle_event("hide_certificate_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_certificate_modal, false)
     |> assign(:certificate_form, default_certificate_form())}
  end

  def handle_event("update_certificate_form", %{"certificate_form" => params}, socket) do
    # Never retain the private key in the LiveView process state: the key field
    # is an uncontrolled textarea (phx-update="ignore") and is read only from
    # the submit params in "save_certificate". Dropping it here keeps plaintext
    # key material out of socket assigns for the life of the modal.
    {:noreply, assign(socket, :certificate_form, Map.delete(params, "key_pem"))}
  end

  def handle_event("save_certificate", %{"certificate_form" => params}, socket) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant_id

      attrs = %{
        name: params["name"],
        cert_pem: params["cert_pem"],
        chain_pem: blank_to_nil(params["chain_pem"]),
        key_pem: params["key_pem"]
      }

      case ServerCertificate
           |> Ash.Changeset.for_create(:create, attrs,
             tenant: tenant_id,
             actor: socket.assigns.current_user
           )
           |> Ash.create() do
        {:ok, _cert} ->
          # PEM material is intentionally discarded here: the form is reset so
          # neither the key nor the certificate body is ever echoed back.
          socket =
            socket
            |> assign(:show_certificate_modal, false)
            |> assign(:certificate_form, default_certificate_form())
            |> reload_certificates()

          notify_parent({:success, "Server certificate uploaded"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error(
            "Failed to upload server certificate for tenant #{tenant_id}: #{inspect(error)}"
          )

          {:noreply, assign(socket, :certificate_form_error, format_ash_error(error))}
      end
    end)
  end

  def handle_event("show_generate_certificate_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_generate_modal, true)
        |> assign(:generate_form, default_generate_form())
        |> assign(:generate_form_error, nil)
        # Cheap single-row existence read, only on modal open (never per render).
        |> assign(:tenant_ca_available, tenant_ca_available?(socket.assigns.tenant_id))

      {:noreply, socket}
    end)
  end

  def handle_event("hide_generate_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_generate_modal, false)
     |> assign(:generate_form, default_generate_form())}
  end

  def handle_event("update_generate_form", %{"generate_form" => params}, socket) do
    {:noreply, assign(socket, :generate_form, params)}
  end

  def handle_event("generate_certificate", %{"generate_form" => params}, socket) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant_id

      attrs =
        %{
          name: params["name"],
          subjects: parse_subjects(params["subjects"])
        }
        |> put_validity_days(params["validity_days"])

      case ServerCertificate
           |> Ash.Changeset.for_create(:generate_from_tenant_ca, attrs,
             tenant: tenant_id,
             actor: socket.assigns.current_user
           )
           |> Ash.create() do
        {:ok, cert} ->
          socket =
            socket
            |> assign(:show_generate_modal, false)
            |> assign(:generate_form, default_generate_form())
            |> assign(:generate_form_error, nil)
            |> reload_certificates()

          # The requested validity is capped at 398 days and at the CA's
          # remaining lifetime, so say what was actually minted.
          notify_parent(
            {:success,
             "Server certificate generated from the tenant CA, valid until " <>
               Calendar.strftime(cert.not_after, "%Y-%m-%d")}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error(
            "Failed to generate server certificate from tenant CA for tenant #{tenant_id}: #{inspect(error)}"
          )

          # Backend messages (TenantCaUnavailable / InvalidSubject /
          # CertificateGenerationFailed) are written for operators — surface
          # them verbatim rather than rewording.
          {:noreply, assign(socket, :generate_form_error, format_ash_error(error))}
      end
    end)
  end

  # Not behind `guard_licensed/2`: deleting is the one write that stays open
  # after the licence lapses (see the moduledoc). The resource's own destroy
  # policy and its in-use validation still apply.
  def handle_event("delete_certificate", %{"id" => id}, socket) do
    case Map.get(socket.assigns.certificates_by_id, id) do
      nil ->
        Logger.warning("Server certificate not found for delete: #{id}")
        notify_parent({:error, "Server certificate not found"})
        {:noreply, socket}

      cert ->
        case Ash.destroy(cert,
               tenant: socket.assigns.tenant_id,
               actor: socket.assigns.current_user
             ) do
          :ok ->
            socket = socket |> assign(:list_error, nil) |> reload_certificates()
            notify_parent({:success, "Server certificate deleted"})
            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete server certificate #{id}: #{inspect(error)}")
            {:noreply, assign(socket, :list_error, format_ash_error(error))}
        end
    end
  end

  # Render helpers (public so the .heex template can call them)

  @doc """
  Expiry presentation for a certificate's `not_after`: `{color, label}` for a
  `reactive_badge`. Red when already expired, yellow when expiring within
  #{@expiry_warning_days} days, green otherwise.
  """
  def expiry_badge(nil), do: {"gray", "No expiry"}

  def expiry_badge(%DateTime{} = not_after) do
    now = DateTime.utc_now()

    cond do
      DateTime.compare(not_after, now) == :lt ->
        {"red", "Expired"}

      DateTime.diff(not_after, now, :day) < @expiry_warning_days ->
        {"yellow", "Expires in #{DateTime.diff(not_after, now, :day)} days"}

      true ->
        {"green", "Valid"}
    end
  end

  @doc """
  Source presentation for a certificate: `{color, label}` for a
  `reactive_badge`. Distinguishes tenant-CA-minted certificates from
  uploaded ones.
  """
  def source_badge(:tenant_ca), do: {"purple", "Tenant CA"}
  def source_badge(_other), do: {"gray", "Uploaded"}

  @doc """
  The delete prompt. Licensed, a site that references the certificate can be
  pointed elsewhere; in delete-only mode it cannot be edited, so it has to go.
  """
  def delete_confirmation(cert, licensed) do
    remedy =
      if licensed,
        do: "Sites referencing it must be updated first.",
        else: "Sites referencing it must be deleted first."

    "Are you sure you want to delete the certificate \"#{cert.name}\"? #{remedy}"
  end

  # Template-facing name for this tab's column; the rendering itself is shared.
  defdelegate format_not_after(datetime),
    to: ReactiveProxyWeb.Live.TenantShow.CertificateTabHelpers,
    as: :format_date

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:server_certificates_tab_notify, msg})
  end

  defp guard_licensed(socket, fun) do
    if socket.assigns.licensed do
      fun.()
    else
      Logger.warning(
        "Refused server-certificate write for tenant #{socket.assigns.tenant_id}: :reverse_proxy feature not licensed"
      )

      notify_parent({:error, "The reverse proxy feature is not licensed for this installation"})

      {:noreply, socket}
    end
  end

  defp reload_certificates(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    certificates =
      case Ash.read(ServerCertificate |> Ash.Query.sort(inserted_at: :asc),
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, certs} ->
          certs

        {:error, error} ->
          Logger.error(
            "Failed to load server certificates for tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:certificates_by_id, Map.new(certificates, &{&1.id, &1}))
    |> assign(:certificate_count, length(certificates))
    |> assign(:all_certificates, certificates)
    |> Pagination.assign_page(:certificates, certificates, socket.assigns.certificates_page)
  end

  defp default_certificate_form do
    %{
      "name" => "",
      "cert_pem" => "",
      "chain_pem" => "",
      "key_pem" => ""
    }
  end

  defp default_generate_form do
    %{
      "name" => "",
      "subjects" => "",
      "validity_days" => to_string(@default_validity_days)
    }
  end

  # One DNS name per line, same shape as the reverse-sites hostnames textarea.
  defp parse_subjects(nil), do: []

  defp parse_subjects(raw) do
    raw
    |> String.split(~r/[\r\n]+/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Omit the argument entirely when left blank so the action's own default
  # (365 days) applies; a non-integer value is passed through so the action's
  # constraint produces the error message.
  defp put_validity_days(attrs, raw) do
    case blank_to_nil(raw) do
      nil ->
        attrs

      value ->
        case Integer.parse(String.trim(value)) do
          {days, ""} -> Map.put(attrs, :validity_days, days)
          _ -> Map.put(attrs, :validity_days, value)
        end
    end
  end

  # Existence check for the tenant's active CA, used to annotate the generate
  # control. Deliberately called only on tenant load and modal open — never
  # from render.
  defp tenant_ca_available?(nil), do: false

  defp tenant_ca_available?(tenant_id) do
    case TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, %{ca_cert_pem: ca_cert_pem}} when is_binary(ca_cert_pem) and ca_cert_pem != "" ->
        true

      {:ok, _other} ->
        false

      {:error, reason} ->
        Logger.warning(
          "No active tenant CA for tenant #{tenant_id} (server certificates tab): #{inspect(reason)}"
        )

        false
    end
  end
end
