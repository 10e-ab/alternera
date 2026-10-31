defmodule AlterneraProxyWeb.TenantShow.AccessCertificatesTab do
  @moduledoc """
  LiveComponent for managing proxy access (client) certificates in the
  tenant page (029-secure-forward-proxy, T025). Distinct from the upstream
  mTLS tab (`ClientCertificatesTab`): these are PUBLIC certificates that
  INBOUND clients present to the proxy's secure listener, each pinned to a
  `AlterneraProxy.Accounts.ProxyUser` the presenting client authenticates
  as (`AlterneraProxy.SSL.ProxyClientCertificate`).

  Rendered as a section of the Proxy Users tab (below `ProxyUsersTab`), not
  as a tab of its own — an access certificate is a credential OF a proxy
  user. On every successful write here the parent LiveView `send_update`s
  the users component so the per-row cert-count indicators and no-cert
  warnings stay in sync.

  Public certificate only — no private key or password is ever uploaded
  or stored, so unlike the 028 tab there are no write-only uncontrolled
  fields. Only derived metadata (subject, fingerprint, validity window,
  active state) plus the bound proxy user is displayed; the PEM itself is
  never rendered back out.

  One exception, outbound only: the Generate flow (`:generate` action)
  mints a keypair server-side and shows the private key EXACTLY ONCE in a
  reveal modal (`@generated_certificate`, the `__metadata__` "shown once"
  idiom from proxy-user password minting). The key exists only in that
  assign, is never logged, and is cleared on close — the reveal cannot be
  reopened; a lost key means delete + generate anew.

  Certificate material is immutable after create — rotation is
  register-new + delete-old, preserving the fingerprint↔proxy-user
  binding `AlterneraProxy.SSL.ProxyClientCertStore` relies on at
  handshake time.

  License gating (`:secure_ingress`, server_certificates_tab precedent):
  the list is always visible; when the feature is not licensed the write
  controls are not rendered and events are refused server-side.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Live.TenantShow.CertificateTabHelpers
  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SSL.Pkcs12
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxyWeb.Live.Shared.Pagination

  @expiry_warning_days 30

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:certificates_by_id, %{})
      |> assign(:certificate_count, 0)
      |> assign(:proxy_users, [])
      |> assign(:show_certificate_modal, false)
      |> assign(:certificate_form, default_certificate_form())
      |> assign(:certificate_form_error, nil)
      |> assign(:show_generate_modal, false)
      |> assign(:generate_form, default_generate_form())
      |> assign(:generate_form_error, nil)
      # One-time reveal payload for a just-generated certificate:
      # %{name, cert_pem, private_key_pem} or nil. The private key lives
      # ONLY here (never logged, never stored) and is nil'ed on close —
      # the reveal cannot be reopened.
      |> assign(:generated_certificate, nil)
      |> assign(:list_error, nil)
      |> assign(:all_certificates, [])
      |> Pagination.assign_page(:certificates, [], 1)

    {:ok, socket}
  end

  @impl true
  # A sibling (the Proxy Users section of this tab) binds and releases
  # certificates when a user is created or edited, so the list here has to be
  # re-read — otherwise a certificate the operator JUST assigned still reads
  # "Unassigned" until the page is reloaded.
  def update(%{reload_certificates: true}, socket) do
    {:ok, reload_certificates(socket)}
  end

  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:licensed, AlterneraProxy.Licensing.feature_enabled?(:secure_ingress))

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> reload_proxy_users()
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

  def handle_event("show_register_certificate_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_certificate_modal, true)
        |> assign(:certificate_form, default_certificate_form())
        |> assign(:certificate_form_error, nil)
        # Refresh the select on every open so newly created proxy users
        # are offered without a full tab reload.
        |> reload_proxy_users()

      {:noreply, socket}
    end)
  end

  def handle_event("hide_certificate_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_certificate_modal, false)
     |> assign(:certificate_form, default_certificate_form())
     |> assign(:certificate_form_error, nil)}
  end

  def handle_event("update_certificate_form", %{"access_certificate_form" => params}, socket) do
    {:noreply, assign(socket, :certificate_form, params)}
  end

  def handle_event("save_certificate", %{"access_certificate_form" => params}, socket) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant_id

      attrs = %{
        name: params["name"],
        description: blank_to_nil(params["description"]),
        cert_pem: params["cert_pem"],
        proxy_user_id: blank_to_nil(params["proxy_user_id"])
      }

      case ProxyClientCertificate
           |> Ash.Changeset.for_create(:create, attrs,
             tenant: tenant_id,
             actor: socket.assigns.current_user
           )
           |> Ash.create() do
        {:ok, _cert} ->
          # The form is reset so the certificate body is never echoed back.
          socket =
            socket
            |> assign(:show_certificate_modal, false)
            |> assign(:certificate_form, default_certificate_form())
            |> assign(:certificate_form_error, nil)
            |> reload_certificates()

          notify_parent({:success, "Access certificate registered"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error(
            "Failed to register proxy access certificate for tenant #{tenant_id}: #{inspect(error)}"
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
        # Same reason as the register modal: refresh the select on every
        # open so newly created proxy users are offered.
        |> reload_proxy_users()

      {:noreply, socket}
    end)
  end

  def handle_event("hide_generate_certificate_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_generate_modal, false)
     |> assign(:generate_form, default_generate_form())
     |> assign(:generate_form_error, nil)}
  end

  def handle_event(
        "update_generate_certificate_form",
        %{"generate_access_certificate_form" => params},
        socket
      ) do
    {:noreply, assign(socket, :generate_form, params)}
  end

  def handle_event(
        "generate_certificate",
        %{"generate_access_certificate_form" => params},
        socket
      ) do
    guard_licensed(socket, fn ->
      tenant_id = socket.assigns.tenant_id

      # A blank validity_days falls through to the action's server-side
      # default (365); Ash casts the string form value to integer and
      # enforces the 1..1095 constraint.
      attrs = %{
        name: params["name"],
        description: blank_to_nil(params["description"]),
        proxy_user_id: blank_to_nil(params["proxy_user_id"]),
        validity_days: blank_to_nil(params["validity_days"])
      }

      case ProxyClientCertificate
           |> Ash.Changeset.for_create(:generate, attrs,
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
            # The ONLY place the private key ever goes: the one-time
            # reveal assign, cleared in "close_generated_certificate".
            |> assign(
              :generated_certificate,
              build_reveal(cert, cert.__metadata__[:private_key_pem], params["p12_passphrase"])
            )
            |> reload_certificates()

          notify_parent({:success, "Access certificate generated"})
          {:noreply, socket}

        {:error, error} ->
          # Safe to inspect: Ash error classes elide the changeset in
          # their Inspect impl ("#Changeset<>"), so the context-stashed
          # private key cannot leak into this log line.
          Logger.error(
            "Failed to generate proxy access certificate for tenant #{tenant_id}: #{inspect(error)}"
          )

          {:noreply, assign(socket, :generate_form_error, format_ash_error(error))}
      end
    end)
  end

  def handle_event("download_generated", %{"format" => format}, socket) do
    case {socket.assigns.generated_certificate, format} do
      {nil, _} ->
        # The reveal is gone (closed, or a reconnect dropped it) — the key is
        # unrecoverable by design, so say so rather than sending an empty file.
        notify_parent({:error, "That one-time download is no longer available"})
        {:noreply, socket}

      {reveal, "p12"} ->
        download_p12(socket, reveal)

      {reveal, "cert_pem"} ->
        {:noreply,
         push_download(
           socket,
           "#{slugify(reveal.name)}-cert.pem",
           "application/x-pem-file",
           reveal.cert_pem
         )}

      # Kept a separate click (and a separate file) from the certificate: the
      # key file is the one that must be stored as a secret, and a single
      # click emitting two downloads trips the browser's
      # multiple-automatic-downloads block — which would silently drop the
      # one file that can never be re-obtained.
      {reveal, "key_pem"} ->
        {:noreply,
         push_download(
           socket,
           "#{slugify(reveal.name)}-key.pem",
           "application/x-pem-file",
           reveal.private_key_pem
         )}

      # `format` is client-supplied, so an unknown value must not raise: this
      # process is the ONLY place the generated private key exists (nothing
      # persists it, by design), so a crash here does not just lose a
      # download — it destroys the key permanently and forces a
      # delete-and-regenerate. A stale DOM after a redeploy is enough to
      # trigger it.
      {_reveal, other} ->
        Logger.warning(
          "Unsupported generated-certificate download format requested: #{inspect(other)}"
        )

        notify_parent({:error, "Unsupported download format"})
        {:noreply, socket}
    end
  end

  def handle_event("close_generated_certificate", _params, socket) do
    # Drop the private key from the socket entirely — the reveal is
    # one-time and cannot be reopened.
    {:noreply, assign(socket, :generated_certificate, nil)}
  end

  def handle_event("deactivate_certificate", %{"id" => id}, socket) do
    toggle_active(socket, id, :deactivate, "deactivated")
  end

  def handle_event("activate_certificate", %{"id" => id}, socket) do
    toggle_active(socket, id, :activate, "activated")
  end

  def handle_event("delete_certificate", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      case Map.get(socket.assigns.certificates_by_id, id) do
        nil ->
          Logger.warning("Proxy access certificate not found for delete: #{id}")
          notify_parent({:error, "Access certificate not found"})
          {:noreply, socket}

        cert ->
          case Ash.destroy(cert,
                 tenant: socket.assigns.tenant_id,
                 actor: socket.assigns.current_user
               ) do
            :ok ->
              socket = socket |> assign(:list_error, nil) |> reload_certificates()
              notify_parent({:success, "Access certificate deleted"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to delete proxy access certificate #{id}: #{inspect(error)}")
              {:noreply, assign(socket, :list_error, format_ash_error(error))}
          end
      end
    end)
  end

  # Render helpers (public so the .heex template can call them)

  @doc """
  Expiry presentation for a certificate's `valid_until`: `{color, label}`
  for an `alternera_badge`. Red "Expired" when `valid_until` is in the past
  (expiry never auto-deactivates), yellow when expiring within
  #{@expiry_warning_days} days, green otherwise.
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

  @doc "Active-state presentation: `{color, label}` for an `alternera_badge`."
  def active_badge(true), do: {"green", "Active"}
  def active_badge(false), do: {"gray", "Inactive"}

  @doc "The bound proxy user's display name; `\"—\"` when not loaded."
  def proxy_user_name(%{proxy_user: %{display_name: name}}) when is_binary(name), do: name
  def proxy_user_name(_cert), do: "—"

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:access_certificates_tab_notify, msg})
  end

  # The reveal carries everything the one-time download needs. The PKCS#12
  # bundle is built HERE, while the key is still in hand — it cannot be
  # rebuilt later, because nothing stores the key.
  defp build_reveal(cert, private_key_pem, passphrase_param) do
    {passphrase, generated?} = p12_passphrase(passphrase_param)

    %{
      name: cert.name,
      cert_pem: cert.cert_pem,
      private_key_pem: private_key_pem,
      p12_passphrase: passphrase,
      # A minted passphrase is a secret the operator has never seen and will
      # never see again; one they typed, they already know. The reveal says
      # which, because "shown once" only carries weight for the first case.
      p12_passphrase_generated?: generated?,
      # nil when openssl is unavailable on this host; the UI then offers PEM
      # only rather than a button that fails.
      p12: build_p12(cert, private_key_pem, passphrase)
    }
  end

  # An operator-supplied passphrase is used as given; otherwise one is minted
  # and shown next to the download, because a .p12 holding a private key is
  # never emitted unprotected.
  defp p12_passphrase(param) when is_binary(param) do
    case String.trim(param) do
      "" -> {generated_passphrase(), true}
      chosen -> {chosen, false}
    end
  end

  defp p12_passphrase(_param), do: {generated_passphrase(), true}

  defp generated_passphrase,
    do: 12 |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false)

  defp build_p12(cert, private_key_pem, passphrase) do
    case Pkcs12.bundle(cert.cert_pem, private_key_pem,
           passphrase: passphrase,
           friendly_name: cert.name
         ) do
      {:ok, der} ->
        der

      {:error, reason} ->
        # Already logged by Pkcs12 with detail; note the consequence here.
        Logger.warning(
          "PKCS#12 download unavailable for generated certificate #{cert.id} " <>
            "(#{inspect(reason)}) — offering PEM only"
        )

        nil
    end
  end

  defp download_p12(socket, %{p12: nil}) do
    notify_parent({:error, "PKCS#12 export is unavailable on this server"})
    {:noreply, socket}
  end

  defp download_p12(socket, reveal) do
    {:noreply,
     push_download(
       socket,
       "#{slugify(reveal.name)}.p12",
       "application/x-pkcs12",
       reveal.p12
     )}
  end

  defp push_download(socket, filename, content_type, content) do
    # Reuses the app-wide "Download" JS hook (assets/js/app.js): base64 in,
    # Blob out. Nothing is written server-side.
    push_event(socket, "download", %{
      filename: filename,
      content_type: content_type,
      content: Base.encode64(content)
    })
  end

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "access-certificate"
      slug -> slug
    end
  end

  defp guard_licensed(socket, fun) do
    if socket.assigns.licensed do
      fun.()
    else
      Logger.warning(
        "Refused proxy access-certificate write for tenant #{socket.assigns.tenant_id}: :secure_ingress feature not licensed"
      )

      notify_parent(
        {:error, "The secure proxy ingress feature is not licensed for this installation"}
      )

      {:noreply, socket}
    end
  end

  defp toggle_active(socket, id, action, past_tense) do
    guard_licensed(socket, fn ->
      case Map.get(socket.assigns.certificates_by_id, id) do
        nil ->
          Logger.warning("Proxy access certificate not found for #{action}: #{id}")
          notify_parent({:error, "Access certificate not found"})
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
              notify_parent({:success, "Access certificate #{past_tense}"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error(
                "Failed to #{action} proxy access certificate #{id}: #{inspect(error)}"
              )

              {:noreply, assign(socket, :list_error, format_ash_error(error))}
          end
      end
    end)
  end

  defp reload_certificates(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    certificates =
      case Ash.read(
             ProxyClientCertificate
             |> Ash.Query.load(:proxy_user)
             |> Ash.Query.sort(inserted_at: :asc),
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, certs} ->
          certs

        {:error, error} ->
          Logger.error(
            "Failed to load proxy access certificates for tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:certificates_by_id, Map.new(certificates, &{&1.id, &1}))
    |> assign(:certificate_count, length(certificates))
    |> assign(:all_certificates, certificates)
    |> Pagination.assign_page(:certificates, certificates, socket.assigns.certificates_page)
  end

  # The register form's proxy-user select: the tenant's proxy users, by
  # display name. A failed read degrades to an empty select (logged).
  defp reload_proxy_users(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    proxy_users =
      case Ash.read(
             ProxyUser
             |> Ash.Query.filter(tenant_id == ^tenant_id)
             |> Ash.Query.select([:id, :display_name, :username])
             |> Ash.Query.sort(display_name: :asc),
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, users} ->
          users

        {:error, error} ->
          Logger.error(
            "Failed to load proxy users for access certificates tab (tenant #{tenant_id}): #{inspect(error)}"
          )

          []
      end

    assign(socket, :proxy_users, proxy_users)
  end

  defp default_certificate_form do
    %{
      "name" => "",
      "description" => "",
      "cert_pem" => "",
      "proxy_user_id" => ""
    }
  end

  defp default_generate_form do
    %{
      "name" => "",
      "description" => "",
      "proxy_user_id" => "",
      "validity_days" => "365",
      "p12_passphrase" => ""
    }
  end
end
