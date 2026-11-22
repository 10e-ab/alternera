defmodule AlterneraProxy.Proxy.ReverseSite do
  @moduledoc """
  Tenant-owned mapping from one or more public hostnames to a single
  upstream target, for the reverse-proxy listener
  (026-reverse-proxy-support).

  The upstream is optional. A site whose `upstream_scheme`,
  `upstream_host` and `upstream_port` are all nil is answer-only: its
  pipelines answer the requests, and a request nothing answered gets the
  proxy's own 404, never a dial. The three are set together or not at all
  (`Validations.UpstreamAllOrNone`, and the
  `reverse_sites_upstream_all_or_none` check constraint).

  See `specs/026-reverse-proxy-support/data-model.md` §1 and
  `specs/026-reverse-proxy-support/contracts/reverse_sites_api.md`.

  Hostnames are managed as a `hostnames` argument (list of strings) on
  `:create`/`:update`, backed by the child `ReverseSiteHostname` resource
  (`AlterneraProxy.Proxy.ReverseSiteHostname`), which carries the GLOBAL
  (cross-tenant) uniqueness constraint — see that resource's moduledoc.

  `server_certificate_id` references `AlterneraProxy.SSL.ServerCertificate`
  via a `belongs_to :server_certificate` relationship, backed by a
  database-level foreign key (`on_delete: :restrict` — see the `postgres
  do references do ... end end` block below). It is also validated at
  write time by `ReverseSite.Changes.EnforceCertificateReference`
  (tenant-scoped existence check, referencing `ServerCertificate` only by
  module atom at runtime so this module keeps no compile-time dependency
  on that resource's internals).
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias AlterneraProxy.Proxy.ReverseSite.Changes.{
    EnforceCertificateReference,
    EnforceSiteLimit,
    ManageHostnames
  }

  alias AlterneraProxy.Accounts.Changes.BroadcastCallerLimitsChanged
  alias AlterneraProxy.Accounts.Validations.UsagePlanInTenant

  alias AlterneraProxy.Proxy.ReverseSite.Validations.{
    AnonymousUsagePlan,
    ClientCertificateSettings,
    FeatureLicensed,
    HostnameCount,
    HostnameSyntax,
    UpstreamAllOrNone,
    UpstreamHostAllowed
  }

  alias AlterneraProxy.Proxy.SiteCache.RefreshChange
  alias AlterneraProxy.Settings.Defaults

  postgres do
    table "reverse_sites"
    repo AlterneraProxy.Repo

    # Existing sites keep signing callers in with API keys alone.
    migration_defaults sign_in_methods: ~s(["api_key"])

    references do
      # FR-016 / PR review finding: enforce at the database layer, not just
      # in `EnforceCertificateReference`/`CertificateNotInUse`. `:restrict`
      # (not `:nilify`) matches `CertificateNotInUse`, which already
      # refuses to destroy a certificate while any site references it —
      # nilifying here would silently contradict that app-layer guard.
      reference :server_certificate, on_delete: :restrict
      # NO ACTION, as `ProxyUser.usage_plan`: a tenant's deletion takes its
      # sites and plans together; `UsagePlan` refuses deleting one in use.
      reference :default_usage_plan, on_delete: :nothing
      reference :anonymous_usage_plan, on_delete: :nothing
    end

    custom_indexes do
      # Already created (hand-written) in 20260721083754_reverse_proxy_support.exs
      # under the same default name; declared here so future codegen runs know
      # it exists instead of dropping or re-creating it.
      index [:tenant_id, :server_certificate_id]
    end

    check_constraints do
      check_constraint :upstream_host, "reverse_sites_upstream_all_or_none",
        check:
          "(upstream_host IS NULL) = (upstream_scheme IS NULL) AND " <>
            "(upstream_host IS NULL) = (upstream_port IS NULL)",
        message: "give the upstream's scheme, host and port together, or none of them"
    end
  end

  json_api do
    type "reverse_site"

    routes do
      base "/tenants/:tenant_id/reverse-sites"
      index :api_read
      get :read
      post :create
      patch :update
      patch :enable, route: "/:id/enable"
      patch :disable, route: "/:id/disable"
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      :enabled,
      :upstream_scheme,
      :upstream_host,
      :upstream_port,
      :host_header_policy,
      :forward_headers,
      :send_traceparent,
      :send_request_start,
      :send_server_timing,
      :server_certificate_id,
      :max_concurrent_connections,
      :upstream_pool_size,
      :upstream_http2_connections,
      :client_certificate,
      :client_ca_pem,
      :hostnames,
      :inserted_at,
      :updated_at
    ]
  end

  actions do
    defaults [:read]

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      accept [
        :name,
        :enabled,
        :upstream_scheme,
        :upstream_host,
        :upstream_port,
        :host_header_policy,
        :forward_headers,
        :send_traceparent,
        :send_request_start,
        :send_server_timing,
        :server_certificate_id,
        :max_concurrent_connections,
        :upstream_pool_size,
        :upstream_http2_connections,
        :client_certificate,
        :client_ca_pem,
        :sign_in,
        :sign_in_methods,
        :api_key_header,
        :trusted_issuer_ids,
        :pass_token_upstream,
        :default_usage_plan_id,
        :anonymous_usage_plan_id,
        :rate_limit_fields
      ]

      argument :hostnames, {:array, :string} do
        allow_nil? false
        constraints min_length: 1
      end

      change AlterneraProxy.Pipelines.Changes.SetTenantFromRoute

      validate {FeatureLicensed, []}
      validate {HostnameSyntax, []}
      validate {HostnameCount, []}
      validate {UpstreamAllOrNone, []}
      validate {UpstreamHostAllowed, []}
      validate {ClientCertificateSettings, []}
      validate {AnonymousUsagePlan, []}

      validate {UsagePlanInTenant, attributes: [:default_usage_plan_id, :anonymous_usage_plan_id]}

      change {EnforceSiteLimit, []}
      change {EnforceCertificateReference, []}
      change {ManageHostnames, []}
      change {RefreshChange, []}

      change {BroadcastCallerLimitsChanged,
              attributes: [:default_usage_plan_id, :anonymous_usage_plan_id]}
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :enabled,
        :upstream_scheme,
        :upstream_host,
        :upstream_port,
        :host_header_policy,
        :forward_headers,
        :send_traceparent,
        :send_request_start,
        :send_server_timing,
        :server_certificate_id,
        :max_concurrent_connections,
        :upstream_pool_size,
        :upstream_http2_connections,
        :client_certificate,
        :client_ca_pem,
        :sign_in,
        :sign_in_methods,
        :api_key_header,
        :trusted_issuer_ids,
        :pass_token_upstream,
        :default_usage_plan_id,
        :anonymous_usage_plan_id,
        :rate_limit_fields
      ]

      argument :hostnames, {:array, :string} do
        allow_nil? true
        constraints min_length: 1
      end

      validate {FeatureLicensed, []}
      validate {HostnameSyntax, []}
      validate {HostnameCount, []}
      validate {UpstreamAllOrNone, []}
      validate {UpstreamHostAllowed, []}
      validate {ClientCertificateSettings, []}
      validate {AnonymousUsagePlan, []}

      validate {UsagePlanInTenant, attributes: [:default_usage_plan_id, :anonymous_usage_plan_id]}

      change {EnforceCertificateReference, []}
      change {ManageHostnames, []}
      change {RefreshChange, []}

      change {BroadcastCallerLimitsChanged,
              attributes: [:default_usage_plan_id, :anonymous_usage_plan_id, :sign_in]}
    end

    update :enable do
      accept []
      require_atomic? false

      validate {FeatureLicensed, []}

      change set_attribute(:enabled, true)
      change {RefreshChange, []}
    end

    update :disable do
      accept []
      require_atomic? false

      validate {FeatureLicensed, []}

      change set_attribute(:enabled, false)
      change {RefreshChange, []}
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Deliberately NOT gated by FeatureLicensed: destroying a site moves
      # the tenant toward the free-tier default (no reverse-proxy sites),
      # and must stay possible after a licence lapse — a tenant holding
      # sites would otherwise be permanently stuck on TenantDeletion's
      # `reverse_sites` blocker. See the `policies do ... end` block below
      # for the matching policy split.
      change {RefreshChange, []}
      change {BroadcastCallerLimitsChanged, []}
    end

    # The first of `hostnames` another site claims, or nil, by the rule a
    # save applies (`ManageHostnames.taken_hostname/2`): an import's
    # preview asks before Apply would be refused. Reads every tenant's
    # names, so only server code calls it (`authorize?: false`); no policy
    # allows it otherwise.
    action :taken_hostname, :string do
      argument :hostnames, {:array, :string}, allow_nil?: false
      argument :site_id, :uuid
      # Names their sites give up in the same import: not a clash.
      argument :released, {:array, :string}, default: []

      run fn input, _context ->
        {:ok,
         ManageHostnames.taken_hostname(
           input.arguments.hostnames,
           input.arguments[:site_id],
           input.arguments[:released] || []
         )}
      end
    end
  end

  policies do
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type([:create, :update]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :reverse_proxy}
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     tenant.id == ^actor(:current_tenant_id) and
                       exists(
                         tenant.memberships,
                         user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                       )
                   )
    end

    # Asking callers to sign in is part of the licensed client auth. Going
    # back to an open site stays free. A stored policy keeps applying after
    # a lapse (`AlterneraProxy.Proxy.ApiKeySignIn`): a protected API does not open by
    # itself.
    policy [
      action_type([:create, :update]),
      {AlterneraProxy.Policies.ChangingAnyAttribute,
       attributes: [
         :sign_in,
         :sign_in_methods,
         :api_key_header,
         :trusted_issuer_ids,
         :pass_token_upstream,
         :default_usage_plan_id,
         :anonymous_usage_plan_id,
         :rate_limit_fields
       ]}
    ] do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :client_auth}
      authorize_if always()
    end

    # :destroy is deliberately NOT covered by the licensing gate above (see
    # the destroy action's comment) — only the tenant_admin role
    # requirement carries over. Declared as its own policy (rather than
    # folded into the block above) so that requirement isn't accidentally
    # lost if the gate is ever restructured.
    policy action_type(:destroy) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     tenant.id == ^actor(:current_tenant_id) and
                       exists(
                         tenant.memberships,
                         user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                       )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(
                     tenant.id == ^actor(:current_tenant_id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    # Public so the nested JSON:API route `/tenants/:tenant_id/reverse-sites/:id`
    # can scope the get-by-id on `:tenant_id` (mirrors
    # `AlterneraProxy.SSL.TenantCertificate`'s `tenant_id` attribute). Not
    # listed in `default_fields`, so it isn't exposed in responses by default.
    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "Display name for this reverse site"
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
      description "Per-site serving switch (independent of tenant/license gating)"
    end

    attribute :upstream_scheme, :atom do
      allow_nil? true
      public? true
      constraints one_of: [:http, :https]
    end

    attribute :upstream_host, :string do
      allow_nil? true
      public? true
      constraints max_length: 255
    end

    attribute :upstream_port, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 65_535
    end

    attribute :host_header_policy, :atom do
      allow_nil? false
      default :preserve
      public? true
      constraints one_of: [:preserve, :rewrite]

      description "FR-010: whether the inbound Host header is preserved or rewritten to the upstream host"
    end

    attribute :forward_headers, :boolean do
      allow_nil? false
      default true
      public? true
      description "FR-011: whether X-Forwarded-For/Proto/Host are injected"
    end

    attribute :send_traceparent, :boolean do
      allow_nil? false
      default false
      public? true

      description "Start a W3C trace for a request that reaches the upstream without a traceparent: the proxy writes one naming the exchange's trace and, as its parent-id, the exchange's own id, so the upstream's logs can be matched to the proxy's recordings. A traceparent the client sent, or a pipeline step wrote, goes as it is."
    end

    attribute :send_request_start, :boolean do
      allow_nil? false
      default false
      public? true

      description "Send X-Request-Start: t=<microseconds since the Unix epoch> with the time the request arrived at the proxy, the header APM agents (New Relic, Datadog and others) read to measure request queueing. Any copy the client sent is replaced."
    end

    attribute :send_server_timing, :boolean do
      allow_nil? false
      default false
      public? true

      description "Add a Server-Timing header to the responses the upstream sends: the proxy's time from the request's arrival to the response head, the request pipelines' evaluation time and the wait for the upstream's response head. A Server-Timing the upstream sent is kept; the proxy adds its own field line. The recording keeps the response as the upstream sent it."
    end

    attribute :sign_in, :atom do
      allow_nil? false
      default :open
      public? true
      constraints one_of: [:open, :optional, :required]

      description "Whether callers sign in: open (no one does; any credential is passed on untouched), optional (a caller may, and a request without a credential goes on anonymous) or required (a request without one that signs in is answered 401). Under optional and required a credential that does not sign in is answered 401, and one that does is removed before the request goes on."
    end

    attribute :sign_in_methods, {:array, :atom} do
      allow_nil? false
      default [:api_key]
      public? true

      constraints min_length: 1,
                  items: [
                    one_of: [:api_key, :jwt, :tenant_token, :client_certificate, :client_address]
                  ]

      description "How callers sign in when sign_in is optional or required: api_key (a proxy user's API key), jwt (a token from one of trusted_issuer_ids), tenant_token (an access token from the tenant's own token endpoint, minted for this site), client_certificate (a proxy user's registered certificate, asked for in the TLS handshake) and client_address (an IP address reserved to a proxy user that signs in by address; only when the request presents no other credential, and only the connection's own address: behind a load balancer it is the balancer's). A credential of a method not listed is not looked at."
    end

    attribute :trusted_issuer_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true
      constraints max_length: 20

      description "The trusted issuers whose tokens sign callers in, for the jwt method. A token of another issuer is not looked at."
    end

    attribute :pass_token_upstream, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether a token that signed a caller in (the jwt method) goes on to the upstream in its Authorization header, for an upstream that checks the same token itself. Off: the proxy removes it, as it always removes an API key."
    end

    attribute :rate_limit_fields, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether responses carry RateLimit-Policy and RateLimit fields, telling a caller with a usage plan what it has left. They name no plan and no caller."
    end

    attribute :api_key_header, :string do
      allow_nil? true
      public? true
      constraints max_length: 100, match: ~r/^[a-z0-9!#$%&'*+.^_`|~-]+$/

      description "The request header the API key is read from, lower case; empty means Authorization, as Bearer <key>."
    end

    attribute :max_concurrent_connections, :integer do
      allow_nil? true
      public? true
      constraints min: 1

      description "Most client connections this site holds open at once; empty means no cap of its own (the tenant's connection quota still applies). Further connections are refused with 503, or GOAWAY on HTTP/2."
    end

    # `Defaults.reverse_site_upstream_pool_size/0` when nil; the max is
    # `Defaults.reverse_site_upstream_pool_size_max/0`.
    attribute :upstream_pool_size, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: Defaults.reverse_site_upstream_pool_size_max()

      description "HTTP/1.1 connections the proxy keeps to this site's upstream, in a pool of the site's own; empty means #{Defaults.reverse_site_upstream_pool_size()}. Requests beyond it wait for a free connection, up to the tenant's pool timeout. A connection is opened when a request needs one and stays open until the upstream closes it, it is found idle past the tenant's idle timeout at its next use, or the site sends nothing for about a minute. A request a pipeline sends elsewhere uses the tenant's forward pool instead."
    end

    # nil takes the tenant's `http2_max_connections_per_host`.
    attribute :upstream_http2_connections, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: Defaults.reverse_site_upstream_http2_connections_max()

      description "HTTP/2 connections the proxy opens to this site's upstream, the site's own; empty means the tenant's HTTP/2 connections per host. Each carries many requests at once; at the limit new requests share the least-loaded connection."
    end

    attribute :client_certificate, :atom do
      allow_nil? false
      default :off
      public? true
      constraints one_of: [:off, :optional, :required]

      description "Whether the TLS listener asks this site's clients for a certificate: off asks for none, optional asks and lets a client without one through, required refuses a client without one in the handshake. A certificate sent is verified against the client CA bundle either way, and its identity reaches the site's pipelines as ${client_cert.*}."
    end

    attribute :client_ca_pem, :string do
      allow_nil? true
      public? true
      constraints max_length: 262_144

      description "PEM bundle of the CA certificates a client certificate must chain to. Needed unless client_certificate is off."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
    end

    # Named distinctly from the `hostnames` aggregate/argument below to avoid
    # any ambiguity when resolving `:hostnames` in queries/loads.
    has_many :hostname_records, AlterneraProxy.Proxy.ReverseSiteHostname do
      destination_attribute :reverse_site_id
    end

    # nil means plain-HTTP-only (FR-016). The generated `server_certificate_id`
    # attribute stays nilable/public/writable, matching prior behavior — see
    # `references do ... end` above for the `on_delete: :restrict` FK.
    belongs_to :server_certificate, AlterneraProxy.SSL.ServerCertificate do
      allow_nil? true
      public? true
      attribute_writable? true
    end

    belongs_to :default_usage_plan, AlterneraProxy.Accounts.UsagePlan do
      allow_nil? true
      public? true
      attribute_writable? true

      description "The usage plan of a caller that signed in and has none of its own (neither its proxy user nor its issuer names one). Empty: such a caller is not limited."
    end

    belongs_to :anonymous_usage_plan, AlterneraProxy.Accounts.UsagePlan do
      allow_nil? true
      public? true
      attribute_writable? true

      description "The usage plan of a caller that did not sign in, counted by its address. Only where sign_in is optional."
    end
  end

  aggregates do
    list :hostnames, :hostname_records, :hostname do
      public? true
      description "Flat list of claimed hostnames (exact and wildcard patterns)"

      # An aggregate authorizes by turning the TARGET resource's read policies
      # into a filter, and that only works for filter checks (see Ash's
      # `authorize?` docs). `ReverseSiteHostname`'s read policy is
      # `accessing_from(ReverseSite, :hostname_records)` — a context check that
      # Ash sets only on the relationship-load path, never for an aggregate —
      # so it evaluated false here and filtered every row away. The result was
      # silent and total: every actor that did not hit the SuperAdminCheck
      # bypass (tenant admins, every tenant-scoped API key) saw
      # `hostnames: []` on every site, in the API and anywhere else this
      # aggregate is read.
      #
      # Skipping the target's policies is safe BECAUSE of the parent's. This
      # aggregate is defined over `has_many :hostname_records`, so it can only
      # ever count rows whose `reverse_site_id` is a site the caller's own
      # (still enforced) ReverseSite policies already returned — the parent
      # query is what scopes visibility, exactly as
      # `ReverseSiteHostname`'s moduledoc describes. Direct reads of that
      # resource stay forbidden by its own policies; this changes only how the
      # hostnames of an ALREADY-VISIBLE site are loaded.
      authorize? false
    end
  end
end
