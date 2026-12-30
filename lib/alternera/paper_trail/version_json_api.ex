defmodule Alternera.PaperTrail.VersionJsonApi do
  @moduledoc """
  Builds the JSON:API + policy DSL injected into AshPaperTrail-generated
  `.Version` resources, exposing version history over JSON:API only when the
  `:version_history` license feature is enabled.

  Wire it from a resource's `paper_trail` block together with
  `version_extensions` that registers the JSON:API extension and the policy
  authorizer (the generated version resource has neither by default):

      paper_trail do
        version_extensions extensions: [AshJsonApi.Resource],
                           authorizers: [Ash.Policy.Authorizer]

        mixin {Alternera.PaperTrail.VersionJsonApi, :build,
               [[type: "test-version", base: "/tenants/:tenant_id/test-versions",
                 table: "tests_versions"]]}

        public_timestamps? true
        # ...existing options...
      end

  Intended for **multitenant** version resources (`Test.Version`,
  `Pipeline.Version`) whose inherited tenancy scopes reads to the request
  tenant automatically. The global `Tenant.Version` would need an additional
  per-tenant filter to avoid cross-tenant reads and is intentionally not wired
  through here.
  """

  # Public attributes on the generated version resource, mirroring the shape
  # the MCP version tools return. `version_inserted_at` is only public when the
  # `paper_trail` block sets `public_timestamps? true`. `user_id` is omitted —
  # it is a belongs_to_actor attribute and not necessarily public.
  @version_fields [
    :version_source_id,
    :version_action_type,
    :version_action_name,
    :changes,
    :version_inserted_at
  ]

  @doc false
  def build(opts) do
    type = Keyword.fetch!(opts, :type)
    base = Keyword.fetch!(opts, :base)

    # `prepare:` names a preparation for the two API reads: a test's
    # versions hold the values it recorded and are masked for the caller
    # (`Testing.Preparations.MaskVersionChanges`).
    prepare =
      case Keyword.get(opts, :prepare) do
        nil -> nil
        module -> quote(do: prepare(unquote(module)))
      end

    quote do
      postgres do
        custom_indexes do
          # `Alternera.DeletedVersionPruner` finds a tenant's deleted
          # sources by their destroy versions, oldest first. Only a deleted
          # source has one, so the index stays small beside the table and
          # the versions of what exists are never read for it. Built
          # concurrently: the tables are large where it matters, and a
          # plain build would hold every save until it is done.
          index [:tenant_id, :version_inserted_at],
            where: "version_action_type = 'destroy'",
            name: unquote("#{Keyword.fetch!(opts, :table)}_destroyed_idx"),
            concurrently: true
        end
      end

      json_api do
        type unquote(type)
        default_fields unquote(@version_fields)
        # `fields[…]=version_source` would embed the record itself through
        # its primary read, which masks nothing.
        hide_fields [:version_source]
        # A filter or a sort runs in SQL on the stored `changes`, before
        # they are masked: which versions came back would tell a masked
        # reader whether a value contains what they guessed.
        derive_filter? false
        derive_sort? false

        routes do
          base unquote(base)
          index :api_read, derive_sort?: false
          get :api_get
        end
      end

      actions do
        # The index reads through a paginated action of its own: `:read` is
        # the AshPaperTrail-generated default that internal callers and the
        # MCP version tools use, and it must keep returning a plain list.
        read :api_read do
          description "Paginated API read for version history"

          pagination offset?: true, keyset?: true, default_limit: 100, max_page_size: 1000

          unquote(prepare)
        end

        read :api_get do
          description "One version record, for the API"
          unquote(prepare)
        end
      end

      policies do
        # AshPaperTrail writes a version row on every parent change; those
        # internal writes must never be license-gated, or paper-trailing (and
        # therefore every parent create/update/destroy) breaks on the free
        # tier. Only reads are licensed.
        bypass action_type([:create, :update, :destroy]) do
          authorize_if always()
        end

        policy action_type(:read) do
          authorize_if {Alternera.Policies.FeatureEnabled, feature: :version_history}
        end
      end
    end
  end
end
