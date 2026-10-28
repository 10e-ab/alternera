defmodule AlterneraProxy.Workers.CertificateExpiryChecker do
  @moduledoc """
  Oban worker that checks certificate expiry across all tenants.

  Scheduled every four hours (`config/runtime.exs`), with a twenty-hour
  uniqueness window so that the extra runs only fill in for a failed one.
  For each tenant, checks:
  - TenantCertificate (active cert) - `valid_until`
  - UpstreamCaCertificate - `valid_until`
  - UpstreamClientCertificate (active) - `valid_until`
  - ProxyClientCertificate (active) - `valid_until`
  - ServerCertificate (reverse-proxy TLS identity) - `not_after`

  Then, once per run rather than per tenant, checks the secure-ingress
  endpoint certificate — the proxy's own TLS identity on the forward-proxy
  port. That is the certificate `SecureIngress` serves: the operator's
  `SECURE_INGRESS_CERTFILE` when one is configured, read from the file, and
  otherwise the active `EndpointCertificate` row. It belongs to the
  installation, so its notification is installation-scoped
  (`tenant_id: nil`) and visible to super admins only.

  Creates persistent notifications for certificates expiring within 30 days,
  and resolves notifications for certificates that are no longer expiring.
  """

  # A bare `:period` integer is SECONDS, so `:timer.hours(20)` was a 2-year
  # window and stopped this check after its first run. 20 hours is kept as the
  # author's intent: the 4-hourly cron is the retry cadence, and one expiry
  # notification a day is enough.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: {20, :hours}]

  require Logger
  require Ash.Query
  import Ash.Expr

  alias AlterneraProxy.Accounts.{Notification, Tenant}
  alias AlterneraProxy.Monitoring.SystemNotifications

  alias AlterneraProxy.Proxy.SecureIngress

  alias AlterneraProxy.SSL.{
    CaNotifications,
    EndpointCertificate,
    EndpointCertificateProvisioner,
    ProxyClientCertificate,
    ServerCertificate,
    TenantCertificate,
    UpstreamCaCertificate,
    UpstreamClientCertificate
  }

  @error_threshold_days 7
  @warning_threshold_days 30

  # Where an installation-scoped notification sends the reader: a tab of the
  # Admin Panel, matching how every other tabbed page here is addressed
  # (`?admin_tab=`, mirroring `?tenants_tab=` in the cert_link/2 clauses
  # below). Kept as a constant because it is the one piece of this worker
  # coupled to a route.
  @installation_notifications_path "/admin?admin_tab=notifications"

  # Shared by the notification the endpoint check writes and the sweep that
  # retires it, so neither can drift from the other's idea of the reference
  # format (`upsert_expiry_notification/7` builds "cert_expiry:<type>:<id>").
  @endpoint_cert_ref_prefix "cert_expiry:endpoint_cert:"

  # What stands in for a row id in the reference of an operator-supplied
  # endpoint certificate, which has no row. Fixed rather than derived from the
  # certificate: there is one such certificate per installation, and a
  # rotation that replaces it with a current one must retire the same
  # notification it raised.
  @operator_endpoint_cert_id "operator_supplied"

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Logger.info("[CertificateExpiryChecker] Starting certificate expiry check")
    actor = AlterneraProxy.SystemActor.new()

    tenants = Ash.read!(Tenant, actor: actor)

    Enum.each(tenants, fn tenant ->
      {:ok, stats} = check_tenant_certificates(tenant, actor)

      Logger.info("[CertificateExpiryChecker] Tenant #{tenant.id}: #{inspect(stats)}")
    end)

    # Installation-wide, so deliberately outside the per-tenant loop.
    {:ok, endpoint_stats} = check_endpoint_certificate(actor)
    Logger.info("[CertificateExpiryChecker] Endpoint certificate: #{inspect(endpoint_stats)}")

    Logger.info("[CertificateExpiryChecker] Completed for #{length(tenants)} tenants")

    :ok
  end

  defp check_tenant_certificates(tenant, actor) do
    # Keep the "no active CA -> 100% HTTPS passthrough" warning in sync (own
    # broadcast on change). Independent of the expiry notifications below.
    CaNotifications.reconcile(tenant.id, actor)

    now = DateTime.utc_now()
    threshold = DateTime.add(now, @warning_threshold_days, :day)

    # Collect all certificates expiring within the warning threshold
    expiring_certs =
      find_expiring_tenant_certs(tenant, threshold, actor) ++
        find_expiring_upstream_ca_certs(tenant, threshold, actor) ++
        find_expiring_client_certs(tenant, threshold, actor) ++
        find_expiring_proxy_client_certs(tenant, threshold, actor) ++
        find_expiring_server_certs(tenant, threshold, actor)

    # Create/update notifications for expiring certs. Only a genuine change
    # counts: the facade also returns `:unchanged` for a refresh that a reader
    # would not notice, and counting those would broadcast on every run for as
    # long as any certificate sits inside the warning window.
    created =
      Enum.count(expiring_certs, fn {type, cert_id, name, valid_until} ->
        upsert_expiry_notification(tenant.id, type, cert_id, name, valid_until, now, actor) in [
          :created,
          :updated
        ]
      end)

    # Resolve notifications for certs no longer expiring
    resolved = resolve_stale_notifications(tenant.id, expiring_certs, actor)

    # Broadcast update if any changes
    if created > 0 || resolved > 0 do
      SystemNotifications.broadcast_change(tenant.id)
    end

    {:ok, %{expiring: length(expiring_certs), created: created, resolved: resolved}}
  end

  # The secure-ingress endpoint certificate (feature 029) is the proxy's own
  # TLS identity on the forward-proxy port. Unlike every certificate above it
  # belongs to the INSTALLATION rather than a tenant, so its notification is
  # installation-scoped (`tenant_id: nil`) and only super admins can see it —
  # an ordinary member's read policy authorizes via
  # `exists(tenant.memberships, ...)`, which cannot match a row that has no
  # tenant to join through.
  #
  # It is worth checking daily even though the in-app generated certificate
  # renews itself (below): production installations front the port with an
  # operator-supplied certificate (`SECURE_INGRESS_CERTFILE`), typically a
  # real-CA one renewed every 90 days, and nothing here can renew that. So the
  # certificate checked is the one `SecureIngress` SERVES — see
  # `served_endpoint_certificate/1`. This certificate has the widest blast
  # radius of any here — when it lapses the secure ingress stops accepting
  # connections for every tenant at once — and the only other warning is a log
  # line at boot, which on a long-running node is stale by definition.
  defp check_endpoint_certificate(actor) do
    now = DateTime.utc_now()

    case served_endpoint_certificate(actor) do
      {:ok, cert} ->
        expiring? = DateTime.diff(cert.valid_until, now, :day) <= @warning_threshold_days

        created =
          if expiring? and
               upsert_expiry_notification(
                 nil,
                 :endpoint_cert,
                 cert.id,
                 cert.name,
                 cert.valid_until,
                 now,
                 actor
               ) in [:created, :updated],
             do: 1,
             else: 0

        # A notification is the right answer for an OPERATOR-supplied
        # certificate — only they can rotate it. The in-app self-provisioned
        # one we can renew ourselves, and must: its only other renewal
        # opportunity is a boot, so a node that stays up simply serves an
        # expired certificate. Renewal rewrites the materialized files and the
        # listener picks them up per connection, no restart involved.
        if expiring?, do: maybe_renew_self_provisioned_endpoint_certificate()

        # Built from the same prefix the sweep filters on, so the two cannot
        # disagree about what an endpoint-certificate reference looks like.
        active_refs =
          if expiring?,
            do: MapSet.new([@endpoint_cert_ref_prefix <> cert.id]),
            else: MapSet.new()

        {:ok,
         endpoint_stats(created, resolve_stale_endpoint_cert_notifications(active_refs, actor))}

      :no_active_certificate ->
        # Nothing serves the port right now. Any surviving warning is stale —
        # "no endpoint certificate at all" is the boot log's job, not a
        # lingering expiry notice about a certificate that is gone.
        {:ok, endpoint_stats(0, resolve_stale_endpoint_cert_notifications(MapSet.new(), actor))}

      {:error, error} ->
        # Nothing is resolved here: we could not look, which is not the same
        # as there being nothing to warn about.
        Logger.error(
          "[CertificateExpiryChecker] Failed to read the endpoint certificate: #{inspect(error)}"
        )

        {:ok, %{created: 0, resolved: 0}}
    end
  end

  # The certificate the secure ingress serves, in the same order
  # `SecureIngress.cert_paths/0` resolves it: the operator's files always win
  # over the generated row. Reading the row regardless used to warn about a
  # generated certificate nothing serves while the operator's own — the one
  # that takes the port down when it lapses — was never looked at.
  #
  # Normalised to `%{id:, name:, valid_until:}` so the caller treats both
  # sources alike.
  defp served_endpoint_certificate(actor) do
    case SecureIngress.configured_cert_paths() do
      %{certfile: certfile} -> operator_endpoint_certificate(certfile)
      nil -> active_endpoint_certificate(actor)
    end
  end

  # Read from the file on every run, not cached: the operator rotates it
  # underneath us and the listener picks the new one up per connection. Named
  # by its path, which is what the operator has to replace.
  defp operator_endpoint_certificate(certfile) do
    case SecureIngress.certificate_expiry(certfile) do
      {:ok, valid_until} ->
        {:ok, %{id: @operator_endpoint_cert_id, name: certfile, valid_until: valid_until}}

      {:error, reason} ->
        {:error, {:operator_certfile, certfile, reason}}
    end
  end

  # The per-tenant path announces its own changes; this one has to as well, or
  # a super admin watching the banner learns that the certificate fronting the
  # port for every tenant is expiring only when they next reload the page.
  defp endpoint_stats(created, resolved) do
    if created > 0 or resolved > 0 do
      SystemNotifications.broadcast_change(nil)
    end

    %{created: created, resolved: resolved}
  end

  # Renew only when this installation actually provisions its own endpoint
  # certificate — the same two gates the boot task uses. An operator who set
  # SECURE_INGRESS_CERTFILE/KEYFILE owns rotation, and a test run must not have
  # a background worker mint rows.
  defp maybe_renew_self_provisioned_endpoint_certificate do
    if Keyword.get(SecureIngress.config(), :provision_endpoint_cert, true) and
         SecureIngress.configured_cert_paths() == nil do
      case EndpointCertificateProvisioner.ensure_provisioned() do
        {:ok, :already_active} ->
          :ok

        {:ok, cert} ->
          Logger.info(
            "[CertificateExpiryChecker] renewed the endpoint certificate — now #{cert.id}, " <>
              "valid until #{cert.valid_until}"
          )

          :ok

        {:error, reason} ->
          # ensure_provisioned/1 logs the detail; this says which caller hit it.
          Logger.error(
            "[CertificateExpiryChecker] endpoint certificate renewal failed: #{inspect(reason)}"
          )

          :ok
      end
    else
      :ok
    end
  end

  # Deliberately a plain filtered read rather than the `get_active` code
  # interface: `get_active` is a `get? true` read, so the empty state arrives
  # as a NotFound error that has to be told apart from a real read failure —
  # and getting that wrong means a DB outage reads as "there is no
  # certificate" and quietly resolves live warnings.
  # `EndpointCertificateProvisioner` carries a recursive `not_found?/1` for
  # exactly that; duplicating it here would be a second copy free to drift.
  # A filtered read has no such ambiguity: empty is `{:ok, []}`, and every
  # `{:error, _}` is genuinely an error.
  defp active_endpoint_certificate(actor) do
    case Ash.read(EndpointCertificate |> Ash.Query.filter(expr(active == true)), actor: actor) do
      {:ok, [cert | _]} ->
        {:ok, %{id: cert.id, name: endpoint_cert_name(cert), valid_until: cert.valid_until}}

      {:ok, []} ->
        :no_active_certificate

      {:error, _} = error ->
        error
    end
  end

  # The hostnames are what an operator recognises (and what a client verifies
  # against); the subject is the fallback when none were recorded.
  defp endpoint_cert_name(cert) do
    case cert.hostnames do
      [_ | _] = hostnames -> Enum.join(hostnames, ", ")
      _ -> cert.subject || "endpoint certificate"
    end
  end

  # Installation-scoped twin of `resolve_stale_notifications/3`. Separate
  # rather than parameterised because the filter differs in kind: `is_nil/1`,
  # not equality against a tenant id (`tenant_id == nil` is never true in SQL).
  #
  # Narrowed to ENDPOINT-CERTIFICATE references on purpose. `active_refs` only
  # ever describes the endpoint certificate, so reconciling it against every
  # installation-scoped expiry notification would silently delete the
  # notifications of any future installation-wide certificate the moment this
  # runs. The per-tenant twin can sweep broadly because its `active_refs`
  # covers all four of its certificate types; this one cannot.
  defp resolve_stale_endpoint_cert_notifications(active_refs, actor) do
    case Ash.read(
           Notification
           |> Ash.Query.filter(
             expr(is_nil(tenant_id) and category == :certificate_expiry and is_nil(resolved_at))
           ),
           actor: actor
         ) do
      {:ok, notifications} ->
        stale =
          notifications
          |> Enum.filter(&String.starts_with?(&1.reference_id, @endpoint_cert_ref_prefix))
          |> Enum.reject(&MapSet.member?(active_refs, &1.reference_id))

        # Through the facade, like the raise path: it owns the resolve action,
        # the already-resolved no-op and the error logging. `broadcast: false`
        # because `endpoint_stats/2` announces once for the whole run.
        Enum.each(stale, fn notification ->
          SystemNotifications.resolve(notification.reference_id, broadcast: false)
        end)

        length(stale)

      {:error, error} ->
        Logger.error(
          "[CertificateExpiryChecker] Failed to read installation notifications: #{inspect(error)}"
        )

        0
    end
  end

  defp find_expiring_tenant_certs(tenant, threshold, actor) do
    # tenant_id filter is auto-injected by Ash multitenancy via the `tenant:` opt
    case Ash.read(
           TenantCertificate
           |> Ash.Query.filter(expr(active == true and valid_until <= ^threshold)),
           actor: actor,
           tenant: tenant.id
         ) do
      {:ok, certs} ->
        Enum.map(certs, &{:tenant_cert, &1.id, &1.name, &1.valid_until})

      {:error, error} ->
        Logger.warning(
          "[CertificateExpiryChecker] Failed to read tenant certs for #{tenant.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp find_expiring_upstream_ca_certs(tenant, threshold, actor) do
    # tenant_id filter is auto-injected by Ash multitenancy via the `tenant:` opt
    case Ash.read(
           UpstreamCaCertificate
           |> Ash.Query.filter(expr(valid_until <= ^threshold)),
           actor: actor,
           tenant: tenant.id
         ) do
      {:ok, certs} ->
        Enum.map(certs, &{:upstream_ca_cert, &1.id, &1.name, &1.valid_until})

      {:error, error} ->
        Logger.warning(
          "[CertificateExpiryChecker] Failed to read upstream CA certs for #{tenant.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp find_expiring_client_certs(tenant, threshold, actor) do
    # Active only, like tenant certs: a deactivated identity is out of
    # dial-path selection, so its looming expiry is not actionable noise.
    # tenant_id filter is auto-injected by Ash multitenancy via the `tenant:` opt
    case Ash.read(
           UpstreamClientCertificate
           |> Ash.Query.filter(expr(active == true and valid_until <= ^threshold)),
           actor: actor,
           tenant: tenant.id
         ) do
      {:ok, certs} ->
        Enum.map(certs, &{:upstream_client_cert, &1.id, &1.name, &1.valid_until})

      {:error, error} ->
        Logger.warning(
          "[CertificateExpiryChecker] Failed to read upstream client certs for #{tenant.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp find_expiring_proxy_client_certs(tenant, threshold, actor) do
    # Active only, like the other cert types: a deactivated registration is
    # out of handshake matching, so its looming expiry is not actionable.
    # tenant_id filter is auto-injected by Ash multitenancy via the `tenant:` opt
    case Ash.read(
           ProxyClientCertificate
           |> Ash.Query.filter(expr(active == true and valid_until <= ^threshold)),
           actor: actor,
           tenant: tenant.id
         ) do
      {:ok, certs} ->
        Enum.map(certs, &{:proxy_client_cert, &1.id, &1.name, &1.valid_until})

      {:error, error} ->
        Logger.warning(
          "[CertificateExpiryChecker] Failed to read proxy client certs for #{tenant.id}: #{inspect(error)}"
        )

        []
    end
  end

  # Reverse-proxy server certificates (feature 026) — the TLS identity a
  # reverse site presents on :8443. No active flag to filter on: a certificate
  # is "in use" by being referenced from a site, and a lapsed one takes that
  # site's TLS down outright, so every stored certificate is reported (same
  # stance as upstream CA certs). The resource names the expiry `not_after`,
  # so it is mapped to the `valid_until` slot the shared tuple expects.
  #
  # Skipped when the reverse proxy is not licensed: the listener is off, the
  # Reverse Sites tab the link points at is hidden, and the resource's own
  # `:destroy` policy is gated — so a notification could neither be acted on
  # nor resolved except by acknowledging it. Any notification created while
  # the feature was on is retired by the sweep, because the finder now
  # contributes nothing to `active_refs`.
  defp find_expiring_server_certs(tenant, threshold, actor) do
    if AlterneraProxy.Licensing.feature_enabled?(:reverse_proxy) do
      read_expiring_server_certs(tenant, threshold, actor)
    else
      []
    end
  end

  defp read_expiring_server_certs(tenant, threshold, actor) do
    # tenant_id filter is auto-injected by Ash multitenancy via the `tenant:` opt
    case Ash.read(
           ServerCertificate
           |> Ash.Query.filter(expr(not_after <= ^threshold)),
           actor: actor,
           tenant: tenant.id
         ) do
      {:ok, certs} ->
        Enum.map(certs, &{:server_cert, &1.id, &1.name, &1.not_after})

      {:error, error} ->
        Logger.warning(
          "[CertificateExpiryChecker] Failed to read server certs for #{tenant.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp upsert_expiry_notification(tenant_id, type, cert_id, name, valid_until, now, _actor) do
    days_until = DateTime.diff(valid_until, now, :day)

    severity =
      if days_until <= @error_threshold_days, do: :error, else: :warning

    reference_id = "cert_expiry:#{type}:#{cert_id}"

    title =
      if days_until < 0 do
        "Certificate Expired"
      else
        "Certificate Expiring"
      end

    message =
      cond do
        days_until < 0 ->
          "#{format_cert_type(type)} \"#{name}\" expired #{abs(days_until)} days ago"

        days_until == 0 ->
          "#{format_cert_type(type)} \"#{name}\" expires today"

        true ->
          "#{format_cert_type(type)} \"#{name}\" expires in #{days_until} days"
      end

    # Through the shared facade: it already owns the fetch -> revive-or-upsert
    # branching, the acknowledged-StaleRecord rescue and the visible-change
    # test. This checker used to hand-roll all three, which is exactly the
    # duplication the facade exists to remove.
    #
    # `broadcast: false` because this worker announces once per tenant per run
    # rather than once per certificate.
    SystemNotifications.upsert(
      reference_id,
      severity,
      title,
      message,
      tenant_id: tenant_id,
      category: :certificate_expiry,
      broadcast: false,
      link: cert_link(tenant_id, type),
      link_text: "View Certificates",
      metadata: %{
        "cert_type" => to_string(type),
        "cert_id" => cert_id,
        "valid_until" => DateTime.to_iso8601(valid_until),
        "days_until_expiry" => days_until
      }
    )
  end

  defp resolve_stale_notifications(tenant_id, expiring_certs, actor) do
    # Get current active reference_ids
    active_refs =
      MapSet.new(expiring_certs, fn {type, cert_id, _name, _valid_until} ->
        "cert_expiry:#{type}:#{cert_id}"
      end)

    # Acknowledged rows are deliberately included. Skipping them used to leave
    # a silenced notification behind after the certificate was renewed, and
    # when that certificate later neared expiry again the upsert hit the
    # acknowledged row and was refused — the operator was never told twice.
    # Marking it recovered frees the slot for the recurrence to revive.
    case Ash.read(
           Notification
           |> Ash.Query.filter(
             expr(
               tenant_id == ^tenant_id and category == :certificate_expiry and
                 is_nil(resolved_at)
             )
           ),
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, notifications} ->
        # Retire notifications whose certs are no longer expiring. The row is
        # kept as history so an operator can still see that a certificate was
        # once close to expiry and was dealt with.
        stale =
          Enum.filter(notifications, fn n ->
            not MapSet.member?(active_refs, n.reference_id)
          end)

        # Through the facade, like the endpoint sweep and the raise path — the
        # two retirement paths in this file must not drift apart.
        Enum.each(stale, fn notification ->
          SystemNotifications.resolve(notification.reference_id,
            tenant_id: tenant_id,
            broadcast: false
          )
        end)

        length(stale)

      {:error, error} ->
        Logger.error(
          "[CertificateExpiryChecker] Failed to read notifications for #{tenant_id}: #{inspect(error)}"
        )

        0
    end
  end

  defp format_cert_type(:tenant_cert), do: "Tenant certificate"
  defp format_cert_type(:upstream_ca_cert), do: "Upstream CA certificate"
  defp format_cert_type(:upstream_client_cert), do: "Upstream client certificate"
  defp format_cert_type(:proxy_client_cert), do: "Access certificate"
  defp format_cert_type(:server_cert), do: "Server certificate"
  defp format_cert_type(:endpoint_cert), do: "Endpoint certificate"

  defp cert_link(tenant_id, :tenant_cert),
    do: "/tenants/#{tenant_id}?tenants_tab=certificates"

  defp cert_link(tenant_id, :upstream_ca_cert),
    do: "/tenants/#{tenant_id}?tenants_tab=ssl_verification"

  defp cert_link(tenant_id, :upstream_client_cert),
    do: "/tenants/#{tenant_id}?tenants_tab=client_certificates"

  # Access certificates live as a section inside the Proxy Users tab
  # (moved there in the 029 amendment-3 restructure, Reverse-Sites precedent).
  defp cert_link(tenant_id, :proxy_client_cert),
    do: "/tenants/#{tenant_id}?tenants_tab=proxy"

  # Server certificates are a section of the Reverse Sites tab (the separate
  # `server_certificates` tab was folded in and is deliberately not aliased).
  defp cert_link(tenant_id, :server_cert),
    do: "/tenants/#{tenant_id}?tenants_tab=reverse_sites"

  # Installation-scoped: no tenant to link into, so this points at the
  # super-admin surface that lists installation notifications.
  defp cert_link(_tenant_id, :endpoint_cert), do: @installation_notifications_path
end
