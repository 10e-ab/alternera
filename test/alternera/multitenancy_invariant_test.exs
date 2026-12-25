defmodule Alternera.MultitenancyInvariantTest do
  @moduledoc """
  Project-wide invariant: every Ash resource that has a `tenant_id`
  attribute MUST also configure `multitenancy` with the attribute
  strategy on `tenant_id` (or be explicitly listed as a known
  exception).

  ## Why this test exists

  Ash's `Ash.read(query, tenant: tenant_id, ...)` argument is silently
  ignored when the resource has no multitenancy block. This is
  catastrophically dangerous: every UI, API, and MCP tool that thinks
  it's filtering to "the current tenant" is actually returning rows
  from EVERY tenant on the system.

  This bit us in production: `WebSocketMessage` had `tenant_id` but no
  multitenancy block, and the LiveView Live Monitor showed messages
  from every other tenant in the system on whichever tenant the
  operator had selected. The session row was correctly tenant-scoped
  (it had multitenancy), but the message rows leaked across.

  Adding a resource that should be tenant-scoped without the
  multitenancy block is a security bug. This test makes that bug
  fail at compile/test time instead of in production.

  ## How to add a new resource

  When you add a new resource with a `tenant_id` attribute, also add:

      multitenancy do
        strategy :attribute
        attribute :tenant_id
      end

  to the resource's body. If the resource is genuinely cross-tenant
  (very rare — think system-global config that happens to reference
  a tenant in some column), add it to `@global_resource_exceptions`
  below with a comment explaining why.
  """

  use ExUnit.Case, async: true

  # Resources that have a `tenant_id` attribute but are intentionally
  # NOT tenant-scoped at the read layer. Add a one-line reason.
  @global_resource_exceptions [
    # A plugin turned off: `tenant_id` nil is the whole installation, a
    # tenant's id that tenant. Read whole into `PluginSwitches`' snapshot
    # by the system actor alone (its policy forbids every other actor);
    # no request reads it with a tenant.
    Alternera.Pipelines.PluginSwitch,

    # Junction table: links users to tenants. Queried by `user_id`
    # across tenants ("which tenants does this user belong to") in
    # auth flows (`live_user_auth.ex`, `mcp_session_tenant.ex`,
    # `layouts.ex`, `settings_live.ex`, etc). Adding attribute
    # multitenancy would require every caller to pre-pick a tenant,
    # which defeats the purpose. Authorization policies in the
    # resource itself enforce that users can only see THEIR
    # memberships.
    Alternera.Accounts.UserTenantMembership,

    # Hostname claim table for reverse-proxy sites (feature 026). Carries
    # the GLOBAL unique index on `hostname` — its entire purpose is that
    # the availability check in `ReverseSite.Changes.ManageHostnames` can
    # see hostnames claimed by EVERY tenant, so two tenants can't claim
    # the same public hostname (FR-008). Attribute multitenancy would
    # scope that check to the caller's own rows and silently break it.
    # `tenant_id` is a denormalized column for vhost-cache loads, not a
    # scoping key. Reads are still safe: the resource's policies forbid
    # all direct access except loads reached THROUGH a visible parent
    # `ReverseSite`, which IS attribute-multitenant.
    Alternera.Proxy.ReverseSiteHostname,

    # Tombstone of a deleted proxy client certificate: looked up GLOBALLY by
    # fingerprint ("did ANOTHER tenant delete this certificate?") and must
    # survive its tenant. `tenant_id` records the deleting tenant. System-only
    # policies forbid every non-system read.
    Alternera.SSL.ProxyClientCertificateTombstone,

    # An assistant conversation (spec 057) belongs to a user, not a tenant:
    # `tenant_id` is the tenant it works in NOW and changes when the user
    # switches tenants mid-conversation, and the user's list of
    # conversations spans tenants. Policies limit every read to the owner.
    Alternera.Assistant.Conversation
  ]

  # Note: there is no `Alternera.RateLimiting` domain module (rate limiting
  # has no Ash resources of its own), so it is intentionally absent from this
  # list. The second test below cross-checks @domains against
  # `Application.spec(:modules)` to catch new domains that get added without
  # being listed here.
  @domains [
    Alternera.Monitoring,
    Alternera.Proxy,
    Alternera.Telemetry,
    Alternera.Pipelines,
    Alternera.Accounts,
    Alternera.SSL,
    Alternera.Testing,
    Alternera.Observatory,
    Alternera.Mcp,
    Alternera.Search,
    Alternera.Editing,
    Alternera.Assistant,
    Alternera.Landscape,
    Alternera.Intakes,
    Alternera.Specs,
    Alternera.Conversations,
    Alternera.Work,
    Alternera.Alerts
  ]

  test "every Ash resource with a tenant_id attribute uses attribute multitenancy on tenant_id" do
    offenders =
      all_resources()
      |> Enum.reject(&(&1 in @global_resource_exceptions))
      |> Enum.filter(&has_tenant_id_attribute?/1)
      |> Enum.reject(&(tenant_id_multitenant?(&1) or operations_only?(&1)))
      |> Enum.sort()

    assert offenders == [],
           """
           The following Ash resources have a `tenant_id` attribute but DO NOT
           configure attribute multitenancy on it. This means
           `Ash.read(query, tenant: tenant_id)` will silently return rows from
           every tenant — a cross-tenant data leak.

           Offenders:
           #{Enum.map_join(offenders, "\n", &"  - #{inspect(&1)}")}

           Fix each by adding to the resource body:

               multitenancy do
                 strategy :attribute
                 attribute :tenant_id
               end

           If a resource is genuinely cross-tenant (very rare), add it to
           `@global_resource_exceptions` in this test with a one-line reason.
           """
  end

  test "@domains list covers every Ash.Domain configured under :alternera" do
    # If a new domain is added but not listed in @domains, this test
    # would silently let resources in that domain skip the invariant
    # check. Catch it via Application.spec/2.
    #
    # Limitation: Application.spec(:modules) only sees modules compiled into
    # the :alternera OTP app. Domains defined in a separate OTP app
    # (e.g. an umbrella child or extracted library) would be silently missed
    # by this guard. Add such apps explicitly here if that ever changes.
    # Resource-package domains (spec 069) are checked by the registry test
    # below; the fixtures in test/support/resource_fixtures are ones.
    declared =
      :alternera
      |> Application.spec(:modules)
      |> Enum.filter(&ash_domain?/1)
      |> Enum.reject(&function_exported?(&1, :__resource_package__, 0))
      |> Enum.sort()

    listed = Enum.sort(@domains)
    missing = declared -- listed
    extra = listed -- declared

    assert missing == [] and extra == [],
           """
           The @domains list in this test must include every Ash.Domain in the project.

             Missing from @domains (add them): #{inspect(missing)}
             Listed but no longer a domain: #{inspect(extra)}
           """
  end

  # Resource packages (spec 069) are their own OTP apps, so the domain guard
  # above cannot see them; the registry lists them. Their resources must keep
  # attribute multitenancy AND the policy prefix that scopes every read and
  # write to the actor's role in the tenant, whatever a package writes.
  test "every resource of a registered resource package is tenant-scoped and keeps the policy prefix" do
    alias Alternera.Resource.Verifiers

    entries = Alternera.Resources.Registry.all()
    assert entries != [], "the test build registers the finance package"

    offenders =
      for %{module: resource} <- entries,
          problems =
            resource
            |> Verifiers.problems()
            |> Enum.filter(fn {rule, _} ->
              rule in [Verifiers.Multitenancy, Verifiers.Policies]
            end),
          not tenant_id_multitenant?(resource) or problems != [],
          do: {resource, problems}

    assert offenders == [],
           "resource package resources break tenant scoping: #{inspect(offenders)}"
  end

  # ---- helpers ----

  defp all_resources do
    Enum.flat_map(@domains, fn domain ->
      try do
        Ash.Domain.Info.resources(domain)
      rescue
        e ->
          # Surface the failure rather than silently returning [] — a broken
          # domain that can't be loaded would otherwise let resources skip
          # the invariant check, defeating the purpose of this guard.
          reraise "Failed to load resources for domain #{inspect(domain)}: #{Exception.message(e)}",
                  __STACKTRACE__
      end
    end)
    |> Enum.uniq()
  end

  defp has_tenant_id_attribute?(resource) do
    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.any?(fn attr -> attr.name == :tenant_id end)
  end

  defp tenant_id_multitenant?(resource) do
    Ash.Resource.Info.multitenancy_strategy(resource) == :attribute and
      Ash.Resource.Info.multitenancy_attribute(resource) == :tenant_id
  end

  # The `catch` clause below suppresses :exit signals and custom throws from
  # `spark_is/0` so a non-Ash module doesn't blow up domain discovery. To
  # avoid the failure mode where a real Ash.Domain whose macro expansion
  # crashes with :exit silently disappears from invariant coverage, log a
  # warning so the swallowed signal is visible in test output.
  defp ash_domain?(module) do
    Code.ensure_loaded?(module) and
      function_exported?(module, :spark_is, 0) and
      module.spark_is() == Ash.Domain
  rescue
    _ -> false
  catch
    kind, reason ->
      require Logger

      Logger.warning(
        "[MultitenancyInvariantTest] ash_domain?/1 swallowed #{kind} for " <>
          "#{inspect(module)}: #{inspect(reason)}. If this is a real Ash.Domain, " <>
          "it will be excluded from invariant coverage."
      )

      false
  end

  # An MCP tool module with routes (`Alternera.Mcp.ApiRoutes`) carries a
  # `tenant_id` only so that a route's path may name it. It has no table and
  # no action that reads or writes records of its own, so there are no rows
  # to leak; one that gains such an action is checked as any resource is.
  defp operations_only?(resource) do
    Ash.DataLayer.data_layer(resource) == Ash.DataLayer.Simple and
      Enum.all?(Ash.Resource.Info.actions(resource), &(&1.type == :action))
  end
end
