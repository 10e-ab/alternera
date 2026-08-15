defmodule ReactiveProxy.Workers.CertificateExpiryChecker do
  @moduledoc """
  Oban worker that checks certificate expiry across all tenants.

  Runs daily at 6am UTC. For each tenant, checks:
  - TenantCertificate (active cert) - `valid_until`
  - UpstreamCaCertificate - `valid_until`

  Creates persistent notifications for certificates expiring within 30 days,
  and resolves notifications for certificates that are no longer expiring.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :timer.hours(20)]

  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.{Notification, Tenant}

  alias ReactiveProxy.SSL.{
    CaNotifications,
    ProxyClientCertificate,
    TenantCertificate,
    UpstreamCaCertificate,
    UpstreamClientCertificate
  }

  @error_threshold_days 7
  @warning_threshold_days 30

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Logger.info("[CertificateExpiryChecker] Starting certificate expiry check")
    actor = ReactiveProxy.SystemActor.new()

    tenants = Ash.read!(Tenant, actor: actor)

    Enum.each(tenants, fn tenant ->
      {:ok, stats} = check_tenant_certificates(tenant, actor)

      Logger.info("[CertificateExpiryChecker] Tenant #{tenant.id}: #{inspect(stats)}")
    end)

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
        find_expiring_proxy_client_certs(tenant, threshold, actor)

    # Create/update notifications for expiring certs
    created =
      Enum.count(expiring_certs, fn {type, cert_id, name, valid_until} ->
        upsert_expiry_notification(tenant.id, type, cert_id, name, valid_until, now, actor)
      end)

    # Resolve notifications for certs no longer expiring
    resolved = resolve_stale_notifications(tenant.id, expiring_certs, actor)

    # Broadcast update if any changes
    if created > 0 || resolved > 0 do
      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "notifications:#{tenant.id}",
        {:notifications_updated, tenant.id}
      )
    end

    {:ok, %{expiring: length(expiring_certs), created: created, resolved: resolved}}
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

  defp upsert_expiry_notification(tenant_id, type, cert_id, name, valid_until, now, actor) do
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

    case Ash.create(
           Notification,
           %{
             tenant_id: tenant_id,
             category: :certificate_expiry,
             severity: severity,
             title: title,
             message: message,
             reference_id: reference_id,
             link: cert_link(tenant_id, type),
             link_text: "View Certificates",
             metadata: %{
               "cert_type" => to_string(type),
               "cert_id" => cert_id,
               "valid_until" => DateTime.to_iso8601(valid_until),
               "days_until_expiry" => days_until
             }
           },
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, _notification} ->
        true

      {:error, error} ->
        Logger.error(
          "[CertificateExpiryChecker] Failed to create notification for #{reference_id}: #{inspect(error)}"
        )

        false
    end
  end

  defp resolve_stale_notifications(tenant_id, expiring_certs, actor) do
    # Get current active reference_ids
    active_refs =
      MapSet.new(expiring_certs, fn {type, cert_id, _name, _valid_until} ->
        "cert_expiry:#{type}:#{cert_id}"
      end)

    # Find existing cert_expiry notifications for this tenant
    case Ash.read(
           Notification
           |> Ash.Query.filter(
             expr(
               tenant_id == ^tenant_id and category == :certificate_expiry and
                 acknowledged == false
             )
           ),
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, notifications} ->
        # Destroy notifications whose certs are no longer expiring
        stale =
          Enum.filter(notifications, fn n ->
            not MapSet.member?(active_refs, n.reference_id)
          end)

        Enum.each(stale, fn notification ->
          case Ash.destroy(notification, actor: actor, tenant: tenant_id) do
            :ok ->
              :ok

            {:error, error} ->
              Logger.error(
                "[CertificateExpiryChecker] Failed to resolve notification #{notification.id}: #{inspect(error)}"
              )
          end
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
end
