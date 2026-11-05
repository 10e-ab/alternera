defmodule AlterneraProxy.SSL.TrustedRoot do
  @moduledoc """
  What the installation knows about one root certificate
  (`AlterneraProxy.SSL.TrustStore`): the operator's decision about a root
  of the host's store (`status`), and whether Mozilla removed it from its
  root store (`mozilla_removed`). The host's store is what an upstream TLS
  dial trusts; a row adds nothing to it.

  A row is made by the first of: an operator's decision
  (`:decide`, described from the host's certificate), or a root of
  Mozilla's removed list (`:record_removal`, from
  `AlterneraProxy.SSL.MozillaRemovedRoots`, with no certificate: the report
  names the root by fingerprint). Either keeps the other's fields.

  A removed root an operator chose to keep trusting is `mozilla_kept`: it
  is no longer flagged. The mark goes with the removal: a list that no
  longer names the root clears both.

  `status` is `:enabled` (trusted when the host's store holds it),
  `:disabled` (not trusted) or `:removed` (not trusted, hidden from the
  default view). It survives every update of Mozilla's list.

  Installation-wide: no tenant. Reads and writes go through
  `AlterneraProxy.SSL.TrustStore` as the system actor; the web layer
  authorizes the operator first. The proxy reads the snapshot
  `AlterneraProxy.SSL.TrustStore` keeps, never this table, on a dial.

  The JSON:API reaches the roots through generic actions only
  (`AlterneraProxy.SSL.TrustStoreApi`, which the MCP tools share), for a
  super admin, so every write goes through `TrustStore` as the screen's do.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias AlterneraProxy.SSL.TrustStoreApi

  postgres do
    table "trusted_roots"
    repo AlterneraProxy.Repo
  end

  # Every route is a generic action answering `TrustStoreApi`'s map, as the
  # MCP tools do; the rows themselves stay off the API.
  json_api do
    type "trusted_root"

    routes do
      base "/trusted-roots"
      route :get, "/", :api_list
      route :post, "/status", :api_set_status
      route :patch, "/options", :api_set_options
      route :get, "/blocked", :api_list_blocked
      route :post, "/blocked", :api_block
      route :delete, "/blocked/:id", :api_unblock
      route :post, "/review", :api_review_removed
      route :post, "/check-update", :api_check_update
      route :post, "/apply-update", :api_apply_update
    end
  end

  actions do
    defaults [:read, :destroy]

    action :api_list, :map do
      description "The roots of the host's store, with their status, whether Mozilla removed each, and the settings."

      argument :status, :string,
        description: "in_use (default: every root not removed), enabled, disabled or removed"

      argument :search, :string,
        description: "Part of a name, organization, subject or fingerprint"

      run fn input, context -> TrustStoreApi.list_roots(input.arguments, context) end
    end

    action :api_set_status, :map do
      description "Set a root enabled, disabled or removed, by its SHA-256 fingerprint."
      argument :fingerprint, :string, allow_nil?: false
      argument :status, :string, allow_nil?: false, description: "enabled, disabled or removed"
      argument :note, :string, constraints: [max_length: 500], description: "Why"
      run fn input, context -> TrustStoreApi.set_root_status(input.arguments, context) end
    end

    action :api_set_options, :map do
      description "What happens to a root Mozilla removed, and how often to check Mozilla's list of removed roots."
      argument :dropped_policy, :string, description: "flag or disable"
      argument :check_interval, :string, description: "off, daily, weekly or monthly (licensed)"
      run fn input, context -> TrustStoreApi.set_options(input.arguments, context) end
    end

    action :api_list_blocked, :map do
      description "The certificates blocked for every tenant, newest first."
      run fn input, context -> TrustStoreApi.list_blocked(input.arguments, context) end
    end

    action :api_block, :map do
      description "Block a certificate for every tenant, wherever it stands in a chain."

      argument :certificate, :string,
        allow_nil?: false,
        description: "A PEM certificate or its SHA-256 fingerprint"

      argument :label, :string, constraints: [max_length: 255]
      argument :note, :string, constraints: [max_length: 500]
      run fn input, context -> TrustStoreApi.block(input.arguments, context) end
    end

    action :api_unblock, :map do
      description "Take an entry off the installation's blocklist."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> TrustStoreApi.unblock(input.arguments, context) end
    end

    action :api_review_removed, :map do
      description "Decide about roots Mozilla removed: turn them off, or keep trusting them (no longer flagged)."

      argument :fingerprints, {:array, :string},
        allow_nil?: false,
        description: "SHA-256 fingerprints of roots Mozilla removed"

      argument :decision, :string, allow_nil?: false, description: "disable or keep"
      argument :note, :string, constraints: [max_length: 500], description: "Why"
      run fn input, context -> TrustStoreApi.review_removed(input.arguments, context) end
    end

    action :api_check_update, :map do
      description "Download Mozilla's list of removed roots and say which roots trusted here it newly removes. Nothing is written."
      run fn input, context -> TrustStoreApi.check_update(input.arguments, context) end
    end

    action :api_apply_update, :map do
      description "Apply Mozilla's list of removed roots, when it is still the one check-update answered."

      argument :sha256, :string,
        allow_nil?: false,
        description: "The list's SHA-256 from check-update"

      run fn input, context -> TrustStoreApi.apply_update(input.arguments, context) end
    end

    create :record_removal do
      description """
      Marks a root as removed from Mozilla's root store, making its row when
      none exists. The upsert touches the removal fields alone, so an
      operator's decision and a certificate already recorded stay.
      """

      upsert? true
      upsert_identity :unique_fingerprint
      upsert_fields [:mozilla_removed, :mozilla_removed_in, :mozilla_removal_ref]

      accept [
        :fingerprint_sha256,
        :label,
        :organization,
        :mozilla_removed_in,
        :mozilla_removal_ref
      ]

      change set_attribute(:mozilla_removed, true)
    end

    update :clear_removal do
      description "Mozilla's list no longer names this root as removed."
      accept []
      change set_attribute(:mozilla_removed, false)
      change set_attribute(:mozilla_removed_in, nil)
      change set_attribute(:mozilla_removal_ref, nil)
      change set_attribute(:mozilla_kept, false)
      change set_attribute(:mozilla_kept_by, nil)
      change set_attribute(:mozilla_kept_at, nil)
    end

    update :keep_removed do
      description "An operator keeps trusting a root Mozilla removed: it is no longer flagged."
      accept [:status_note]
      argument :changed_by, :string, allow_nil?: true
      change set_attribute(:mozilla_kept, true)
      change set_attribute(:mozilla_kept_by, arg(:changed_by))
      change set_attribute(:mozilla_kept_at, &DateTime.utc_now/0)
    end

    create :decide do
      description """
      Records an operator's decision about a root of the host's store that
      has no row yet, described from its certificate.
      """

      accept [
        :fingerprint_sha256,
        :label,
        :subject,
        :organization,
        :not_before,
        :not_after,
        :cert_pem,
        :status,
        :status_note
      ]

      argument :changed_by, :string, allow_nil?: true

      change set_attribute(:status_changed_by, arg(:changed_by))
      change set_attribute(:status_changed_at, &DateTime.utc_now/0)
    end

    update :set_status do
      accept [:status, :status_note]
      argument :changed_by, :string, allow_nil?: true

      change set_attribute(:status_changed_by, arg(:changed_by))
      change set_attribute(:status_changed_at, &DateTime.utc_now/0)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # The API's actions: a super admin of a licensed installation, and a
    # key with the super_admin role.
    policy action([
             :api_list,
             :api_set_status,
             :api_set_options,
             :api_list_blocked,
             :api_block,
             :api_unblock,
             :api_review_removed,
             :api_check_update,
             :api_apply_update
           ]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if {AlterneraProxy.Policies.SuperAdminCheck, []}
    end

    # The rows: written through `TrustStore` only, after the web layer or
    # the policy above has authorized the operator.
    policy action_type([:read, :create, :update, :destroy]) do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      public? true
      description "Lowercase hex SHA-256 of the certificate DER"
    end

    attribute :label, :string do
      allow_nil? false
      public? true
      description "The root's name: Mozilla's, or the certificate's"
    end

    attribute :subject, :string do
      allow_nil? true
      public? true
    end

    attribute :organization, :string do
      allow_nil? true
      public? true
    end

    attribute :not_before, :utc_datetime do
      allow_nil? true
      public? true
    end

    attribute :not_after, :utc_datetime do
      allow_nil? true
      public? true
    end

    attribute :cert_pem, :string do
      allow_nil? true
      public? true
      constraints trim?: false
    end

    attribute :status, :atom do
      allow_nil? false
      default :enabled
      public? true
      constraints one_of: [:enabled, :disabled, :removed]
    end

    attribute :mozilla_removed, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether Mozilla's list of removed roots names this root"
    end

    attribute :mozilla_removed_in, :string do
      allow_nil? true
      public? true
      description "The NSS and Firefox releases that removed it, as the list says"
    end

    attribute :mozilla_removal_ref, :string do
      allow_nil? true
      public? true
      description "The removal's bug URL or date, as the list says"
    end

    attribute :mozilla_kept, :boolean do
      allow_nil? false
      default false
      public? true
      description "An operator keeps trusting this removed root; it is not flagged"
    end

    attribute :mozilla_kept_by, :string do
      allow_nil? true
      public? true
    end

    attribute :mozilla_kept_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :status_note, :string do
      allow_nil? true
      public? true
      constraints max_length: 500
    end

    attribute :status_changed_by, :string do
      allow_nil? true
      public? true
    end

    attribute :status_changed_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  identities do
    identity :unique_fingerprint, [:fingerprint_sha256]
  end
end
