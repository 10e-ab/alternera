defmodule AlterneraProxy.Resource do
  @moduledoc """
  An Ash resource of a resource package: reference data the proxy hosts, with
  a UI, a REST API, MCP tools and pipeline lookups built from the definition.

      defmodule Finance.Currency do
        use AlterneraProxy.Resource,
          domain: Finance.Resources,
          id: "currency",
          table: "currencies"

        alternera_resource do
          label "Currencies"
          list_fields [:code, :name]
          lookup_key :code
        end

        attributes do
          uuid_primary_key :id
          attribute :code, :string, allow_nil?: false, public?: true
          attribute :name, :string, allow_nil?: false, public?: true
        end

        identities do
          identity :code, [:code]
        end

        actions do
          defaults [:read, :destroy, create: :*, update: :*]
        end
      end

  `use` expands to `use Ash.Resource` with AshPostgres, the policy
  authorizer and the extensions `AlterneraProxy.Resource.Extension`,
  `AshJsonApi.Resource` and `AshPaperTrail.Resource`, and writes what every
  resource of a package must have:

  - the table `resources_<package id>.<table>` on `AlterneraProxy.Resource.Repo`;
  - attribute multitenancy on `tenant_id`, the attribute and a unique index
    on `(tenant_id, <primary key>)`. There is no foreign key to the proxy's
    tenants: the resource repo may be on another database, so the proxy
    deletes a tenant's records itself;
  - every `belongs_to` matched on the tenant too, so the database refuses a
    reference to another tenant's record
    (`AlterneraProxy.Resource.Transformers.AddTenantReferences`), and a check
    before each create and update that answers it as an error on the field
    (`AlterneraProxy.Resource.Changes.CheckTenantReferences`);
  - the paper trail in `:snapshot` mode with a version on destroy and the
    actor's id on each version;
  - the policy prefix: the system bypass, the licence and the tenant role.
    Policies of your own are added after it and can only narrow access;
  - a change on every destroy that reports a delete the database refuses for
    references as `AlterneraProxy.Resource.Errors.Referenced` (409 over REST);
  - with `cache` on in `alternera_resource`, a change on every create, update
    and destroy that tells the host, after the transaction, which record
    changed (`AlterneraProxy.Resource.Transformers.AddCacheChange`).

  `AlterneraProxy.Resource.Verifiers` lists the rules the compile enforces.
  Other `use Ash.Resource` options (`extensions:`, `notifiers:`, …) pass
  through.
  """

  @sdk_version 1

  @id_format ~r/^[a-z][a-z0-9_]{0,30}$/
  @table_format ~r/^[a-z][a-z0-9_]{0,50}$/

  @doc "The major of the resource contract this SDK implements."
  @spec sdk_version() :: pos_integer()
  def sdk_version, do: @sdk_version

  @doc "Whether `id` is a valid package or resource id."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and Regex.match?(@id_format, id)

  defmacro __using__(opts) do
    # Expanded as Ash expands a resource's `domain:`, with no dependency on
    # the domain: the domain lists the resource at compile time, so one back
    # would be a cycle (`mix xref graph --format cycles`). The package id is
    # still read at compile time (`package_of!/2`), so a domain whose id
    # changes needs its resources recompiled with it.
    domain =
      opts
      |> Keyword.fetch!(:domain)
      |> Spark.Dsl.Extension.expand_alias_no_require(__CALLER__)

    id = Keyword.fetch!(opts, :id)
    table = Keyword.fetch!(opts, :table)

    unless valid_id?(id) do
      raise ArgumentError,
            "#{inspect(__CALLER__.module)}: resource id #{inspect(id)} must match #{inspect(Regex.source(@id_format))}"
    end

    unless is_binary(table) and Regex.match?(@table_format, table) do
      raise ArgumentError,
            "#{inspect(__CALLER__.module)}: table #{inspect(table)} must match #{inspect(Regex.source(@table_format))}"
    end

    package = package_of!(domain, __CALLER__.module)
    schema = "resources_#{package.id}"

    identity = %{
      package_id: package.id,
      resource_id: id,
      table: table,
      schema: schema,
      domain: domain
    }

    {extensions, rest} = Keyword.pop(Keyword.drop(opts, [:id, :table]), :extensions, [])
    {authorizers, rest} = Keyword.pop(rest, :authorizers, [])

    ash_opts =
      Keyword.merge(rest,
        domain: domain,
        data_layer: AshPostgres.DataLayer,
        authorizers: Enum.uniq([Ash.Policy.Authorizer | authorizers]),
        extensions:
          Enum.uniq(
            [AlterneraProxy.Resource.Extension, AshJsonApi.Resource, AshPaperTrail.Resource] ++
              extensions
          )
      )

    quote do
      use Ash.Resource, unquote(ash_opts)

      @alternera_resource_identity unquote(Macro.escape(identity))

      @doc false
      def __alternera_resource__, do: @alternera_resource_identity

      postgres do
        repo(AlterneraProxy.Resource.Repo)
        schema(unquote(schema))
        table(unquote(table))
      end

      multitenancy do
        strategy(:attribute)
        attribute(:tenant_id)
      end

      paper_trail do
        change_tracking_mode(:snapshot)
        store_action_name?(true)
        reference_source?(false)
        attributes_as_attributes([:tenant_id])
        create_version_on_destroy?(true)
        public_timestamps?(true)
        mixin({AlterneraProxy.Resource.VersionMixin, :mixin, [unquote(schema)]})
      end

      policies do
        bypass AlterneraProxy.Resource.Checks.System do
          authorize_if(always())
        end

        policy action_type([:create, :read, :update, :action]) do
          forbid_unless(AlterneraProxy.Resource.Checks.Licensed)
          authorize_if(AlterneraProxy.Resource.Checks.TenantRole)
        end

        policy action_type(:destroy) do
          authorize_if(AlterneraProxy.Resource.Checks.TenantRole)
        end
      end

      changes do
        change(AlterneraProxy.Resource.Changes.RefuseReferencedDelete, on: [:destroy])
        change(AlterneraProxy.Resource.Changes.CheckTenantReferences, on: [:create, :update])
      end

      attributes do
        attribute :tenant_id, :uuid do
          allow_nil?(false)
          writable?(false)
          public?(false)
          description("The tenant the record belongs to.")
        end
      end
    end
  end

  defp package_of!(domain, module) do
    case Code.ensure_compiled(domain) do
      {:module, ^domain} ->
        if function_exported?(domain, :__resource_package__, 0) do
          domain.__resource_package__()
        else
          raise ArgumentError,
                "#{inspect(module)}: domain #{inspect(domain)} must `use AlterneraProxy.Resource.Domain`"
        end

      {:error, reason} ->
        raise ArgumentError,
              "#{inspect(module)}: domain #{inspect(domain)} could not be compiled (#{inspect(reason)})"
    end
  end
end
