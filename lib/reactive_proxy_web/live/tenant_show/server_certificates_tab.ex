defmodule ReactiveProxyWeb.TenantShow.ServerCertificatesTab do
  @moduledoc """
  LiveComponent for managing reverse-proxy server certificates in the tenant
  page (026-reverse-proxy-support, T031). Distinct from the MITM CA tab
  (`CertificatesTab`): these are the TLS server certificates a reverse site
  presents to inbound clients.

  The private key crosses the UI exactly once, as the write-only `key_pem`
  textarea — encryption happens inside the resource change
  (`ValidateAndDeriveCertificateMetadata`), so this component never touches
  Vault and never renders key or certificate PEM material back out. Only
  derived metadata (subjects, validity window, fingerprint) is displayed.

  License gating (FR-030): the tab is always visible; when the
  `:reverse_proxy` licensed feature is off, write controls are disabled and a
  "requires license" notice is shown.
  """

  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.SSL.ServerCertificate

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
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:licensed, ReactiveProxy.Licensing.feature_enabled?(:reverse_proxy))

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
    {:noreply, assign(socket, :certificate_form, params)}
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

  def handle_event("delete_certificate", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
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
    end)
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

  def format_not_after(nil), do: "—"
  def format_not_after(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d")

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
    |> stream(:certificates, certificates, reset: true)
  end

  defp default_certificate_form do
    %{
      "name" => "",
      "cert_pem" => "",
      "chain_pem" => "",
      "key_pem" => ""
    }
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
