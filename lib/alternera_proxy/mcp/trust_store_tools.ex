defmodule AlterneraProxy.Mcp.TrustStoreTools do
  @moduledoc """
  MCP tools for the roots upstream TLS dials trust and the certificates
  they refuse (`AlterneraProxy.SSL.TrustStore`). They call
  `AlterneraProxy.SSL.TrustStoreApi`, as the JSON:API routes on
  `SSL.TrustedRoot` and `SSL.TenantCertificateDistrust` do, so both answer
  the same.

  The installation's list and blocklist are for a `super_admin` key; the
  tenant's own narrowing is read by any member and written by a tenant
  admin, as on its SSL Verification tab.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.SSL.TrustStoreApi

  @installation_actions [
    :list_trusted_roots,
    :set_trusted_root_status,
    :set_trusted_roots_options,
    :list_blocked_certificates,
    :block_certificate,
    :unblock_certificate,
    :review_removed_roots,
    :check_trusted_roots_update,
    :apply_trusted_roots_update
  ]

  actions do
    # --- The installation's list (super admin) ---

    action :list_trusted_roots, :map do
      description "The roots of the proxy host's store, whether Mozilla removed each, and the settings."

      argument :status, :string,
        description: "in_use (default: every root not removed), enabled, disabled or removed"

      argument :search, :string,
        description: "Part of a name, organization, subject or fingerprint"

      run fn input, context -> TrustStoreApi.list_roots(input.arguments, context) end
    end

    action :set_trusted_root_status, :map do
      description "Set a root of the host's store enabled, disabled or removed."

      argument :fingerprint, :string,
        allow_nil?: false,
        description: "The root's SHA-256 fingerprint (any case, colons allowed)"

      argument :status, :string, allow_nil?: false, description: "enabled, disabled or removed"
      argument :note, :string, constraints: [max_length: 500], description: "Why"
      run fn input, context -> TrustStoreApi.set_root_status(input.arguments, context) end
    end

    action :set_trusted_roots_options, :map do
      description "What happens to a root Mozilla removed, and how often to check Mozilla's list of removed roots."

      argument :dropped_policy, :string,
        description: "flag (stays trusted, raised as a notification) or disable (turned off)"

      argument :check_interval, :string,
        description:
          "off, daily, weekly or monthly; a scheduled check applies a changed list; licensed"

      run fn input, context -> TrustStoreApi.set_options(input.arguments, context) end
    end

    action :list_blocked_certificates, :map do
      description "The certificates blocked for every tenant."
      run fn input, context -> TrustStoreApi.list_blocked(input.arguments, context) end
    end

    action :block_certificate, :map do
      description "Block a certificate for every tenant."

      argument :certificate, :string,
        allow_nil?: false,
        description: "A PEM certificate, or its SHA-256 fingerprint"

      argument :label, :string,
        constraints: [max_length: 255],
        description: "Its name; taken from the certificate when left out"

      argument :note, :string, constraints: [max_length: 500], description: "Why"
      run fn input, context -> TrustStoreApi.block(input.arguments, context) end
    end

    action :unblock_certificate, :map do
      description "Take an entry off the installation's blocklist."

      argument :id, :uuid,
        allow_nil?: false,
        description: "The entry, from list_blocked_certificates"

      run fn input, context -> TrustStoreApi.unblock(input.arguments, context) end
    end

    action :review_removed_roots, :map do
      description "Turn off, or keep trusting, roots Mozilla removed."

      argument :fingerprints, {:array, :string},
        allow_nil?: false,
        description: "SHA-256 fingerprints of roots Mozilla removed"

      argument :decision, :string,
        allow_nil?: false,
        description: "disable (no tenant trusts them) or keep (trusted, no longer flagged)"

      argument :note, :string, constraints: [max_length: 500], description: "Why"
      run fn input, context -> TrustStoreApi.review_removed(input.arguments, context) end
    end

    action :check_trusted_roots_update, :map do
      description "Download Mozilla's list of removed roots and say which roots it newly names."
      run fn input, context -> TrustStoreApi.check_update(input.arguments, context) end
    end

    action :apply_trusted_roots_update, :map do
      description "Apply Mozilla's list of removed roots; flags or turns off the roots it names."

      argument :sha256, :string,
        allow_nil?: false,
        description: "The list's SHA-256, as check_trusted_roots_update answered it"

      run fn input, context -> TrustStoreApi.apply_update(input.arguments, context) end
    end

    # --- The tenant's own narrowing ---

    action :get_tenant_trust, :map do
      description "Which roots of the host's store this tenant trusts, and its blocklist."
      run fn input, context -> TrustStoreApi.tenant_view(input.arguments, context) end
    end

    action :set_tenant_root_trusted, :map do
      description "Turn a root off, or back on, for this tenant alone."

      argument :fingerprint, :string,
        allow_nil?: false,
        description: "The root's SHA-256 fingerprint"

      argument :trusted, :boolean, allow_nil?: false, description: "false turns it off here"
      run fn input, context -> TrustStoreApi.set_tenant_root_trusted(input.arguments, context) end
    end

    action :set_tenant_trust_options, :map do
      description "What happens, for this tenant, to a root Mozilla removed."

      argument :dropped_policy, :string,
        allow_nil?: false,
        description: "inherit (as the installation) or disable (turned off for this tenant)"

      run fn input, context -> TrustStoreApi.set_tenant_options(input.arguments, context) end
    end

    action :block_certificate_for_tenant, :map do
      description "Block a certificate for this tenant alone."

      argument :certificate, :string,
        allow_nil?: false,
        description: "A PEM certificate, or its SHA-256 fingerprint"

      argument :label, :string, constraints: [max_length: 255], description: "Its name"
      argument :note, :string, constraints: [max_length: 500], description: "Why"
      run fn input, context -> TrustStoreApi.tenant_block(input.arguments, context) end
    end

    action :unblock_certificate_for_tenant, :map do
      description "Take an entry off this tenant's blocklist."
      argument :id, :uuid, allow_nil?: false, description: "The entry, from get_tenant_trust"
      run fn input, context -> TrustStoreApi.tenant_unblock(input.arguments, context) end
    end
  end

  policies do
    # The installation's list: every tenant's trust, so a super_admin key.
    policy action(@installation_actions) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:super_admin]}
    end

    policy action(:get_tenant_trust) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([
             :set_tenant_root_trusted,
             :set_tenant_trust_options,
             :block_certificate_for_tenant,
             :unblock_certificate_for_tenant
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end
end
