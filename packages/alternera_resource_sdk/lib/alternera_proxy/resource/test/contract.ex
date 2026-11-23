defmodule AlterneraProxy.Resource.Test.Contract do
  @moduledoc """
  The contract test kit for a resource package, run with no proxy around.

      defmodule Finance.ContractTest do
        use AlterneraProxy.Resource.Test.Contract

        resource_package_contract Finance.Resources,
          samples: %{Finance.Currency => %{code: "SEK"}}
      end

  For each resource of the domain it generates tests that:

  - check every rule of `AlterneraProxy.Resource.Verifiers` on the compiled resource;
  - (once per package) refuse a migration that drops functions, as the
    `down` `ash.codegen` writes for the extensions migration does: on the
    proxy's database Ash's functions are the proxy's too;
  - find a migration that creates its table and its versions table in the
    package's schema with an index on `tenant_id`, and a snapshot of each
    under the snapshots directory;
  - create, read, update and destroy a record in two stand-in tenants and
    find each tenant's record only in that tenant;
  - find a version row for each write, carrying the actor's id;
  - with `cache` on, tell the host of each committed write; without it,
    tell it nothing;
  - refuse writes to an actor without `tenant_admin`, and reads when the
    host is not licensed (a destroy still works then);
  - refuse, as an error on the reference's field, a create or an update
    whose `belongs_to` names a record of another tenant.

  It also checks the package's page of the user guide, when the domain has
  one (`docs:`): its front matter has `title`, `section: Resource packages`,
  `order`, `summary` and `verified`, and no `licensed`.

  Options: `:samples` (see `AlterneraProxy.Resource.Test.Samples`),
  `:priv` (the directory holding `migrations`, default
  `"priv/resource_repo"`) and `:snapshots` (default
  `"priv/resource_snapshots"`). The test database comes from
  `AlterneraProxy.Resource.Test.start_database!/2` in `test_helper.exs`.
  """

  defmacro __using__(_opts) do
    quote do
      use ExUnit.Case, async: true

      import AlterneraProxy.Resource.Test.Contract,
        only: [resource_package_contract: 1, resource_package_contract: 2]

      setup {AlterneraProxy.Resource.Test, :checkout}
    end
  end

  @doc "Generates the contract tests for every resource of `domain`."
  defmacro resource_package_contract(domain, opts \\ []) do
    quote bind_quoted: [domain: domain, opts: opts] do
      alias AlterneraProxy.Resource.Test.Contract

      @contract_samples Keyword.get(opts, :samples, %{})
      @contract_priv Keyword.get(opts, :priv, "priv/resource_repo")
      @contract_snapshots Keyword.get(opts, :snapshots, "priv/resource_snapshots")

      test "#{inspect(domain)} is a resource package" do
        Contract.assert_package(unquote(domain))
      end

      test "#{inspect(domain)}'s migrations leave the shared functions in place" do
        Contract.assert_keeps_shared_functions(@contract_priv)
      end

      for resource <- Contract.resources(domain) do
        @contract_resource resource

        describe inspect(resource) do
          test "keeps every contract rule" do
            Contract.assert_rules(@contract_resource)
          end

          test "has a migration and a snapshot for its tables" do
            Contract.assert_migrated(@contract_resource, @contract_priv, @contract_snapshots)
          end

          test "creates, reads, updates and destroys per tenant, with versions" do
            Contract.assert_crud(@contract_resource, @contract_samples)
          end

          test "refuses writes without tenant_admin and reads without a licence" do
            Contract.assert_access(@contract_resource, @contract_samples)
          end

          test "refuses a reference to another tenant's record, on the field" do
            Contract.assert_tenant_references(@contract_resource, @contract_samples)
          end
        end
      end
    end
  end

  import ExUnit.Assertions

  require Ash.Query

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Test
  alias AlterneraProxy.Resource.Test.Host
  alias AlterneraProxy.Resource.Test.Samples
  alias AlterneraProxy.Resource.Verifiers
  alias AlterneraProxy.Resource.Verifiers.Expose

  @doc false
  def resources(domain) do
    domain |> Ash.Domain.Info.resources() |> Enum.filter(&Info.resource?/1)
  end

  @doc false
  def assert_package(domain) do
    assert function_exported?(domain, :__resource_package__, 0),
           "#{inspect(domain)} must `use AlterneraProxy.Resource.Domain`"

    %{id: id, sdk: sdk} = domain.__resource_package__()
    assert AlterneraProxy.Resource.valid_id?(id)

    assert sdk == AlterneraProxy.Resource.sdk_version(),
           "#{inspect(domain)} is written against sdk #{sdk}"

    assert resources(domain) != [], "#{inspect(domain)} has no resource of a resource package"

    for resource <- resources(domain) do
      assert Info.identity(resource).package_id == id,
             "#{inspect(resource)} belongs to another package's domain"
    end

    assert_docs(domain)
  end

  # The page `docs:` embeds: the front matter the proxy's guide needs, which
  # it checks again when it builds (a proxy build fails on a bad page; this
  # says so in the package's own tests first).
  @doc false
  def assert_docs(domain) do
    case domain.__resource_package__().docs do
      nil ->
        :ok

      text ->
        meta = front_matter(text)

        for key <- ~w(title section order summary verified) do
          assert Map.has_key?(meta, key),
                 "#{inspect(domain)}'s docs page needs `#{key}` in its front matter"
        end

        assert meta["section"] == "Resource packages",
               "#{inspect(domain)}'s docs page must have `section: Resource packages`"

        refute Map.has_key?(meta, "licensed"),
               "#{inspect(domain)}'s docs page cannot name `licensed`: the resources licence gates it"

        :ok
    end
  end

  defp front_matter(text) do
    case Regex.run(~r/\A---\r?\n(.*?)\r?\n---\r?\n/s, text) do
      [_, block] ->
        for line <- String.split(block, ~r/\r?\n/),
            [key, value] <- [String.split(line, ":", parts: 2)],
            into: %{},
            do: {String.trim(key), value |> String.trim() |> String.trim("\"")}

      nil ->
        flunk("the docs page has no front matter (a `---` block first)")
    end
  end

  @doc false
  def assert_rules(resource) do
    assert Verifiers.problems(resource) == []
  end

  # `ash.codegen` writes an extensions migration whose `down` drops Ash's
  # functions; on the proxy's database they are the proxy's too.
  @doc false
  def assert_keeps_shared_functions(priv) do
    for path <- Path.wildcard(Path.join([priv, "migrations", "*.exs"])),
        File.read!(path) =~ ~r/DROP\s+FUNCTION/i do
      flunk(
        "#{path} drops functions in a migration; on the proxy's database they are the proxy's too. " <>
          "Leave its `down` empty (`def down, do: :ok`)"
      )
    end

    :ok
  end

  @doc false
  def assert_migrated(resource, priv, snapshots) do
    %{schema: schema, table: table} = Info.identity(resource)
    migrations = Path.wildcard(Path.join([priv, "migrations", "*.exs"]))
    sources = Enum.map(migrations, &File.read!/1)

    for name <- [table, "#{table}_versions"] do
      assert Enum.any?(
               sources,
               &(&1 =~ "create table(:#{name}," and &1 =~ ~s|prefix: "#{schema}"|)
             ),
             "no migration under #{priv}/migrations creates #{schema}.#{name}; run `mix ash.codegen`"

      # The table's unique (tenant_id, id), which a reference of another
      # record is matched on; its versions table's plain tenant_id index.
      assert Enum.any?(sources, &(&1 =~ ~r/index\(:#{name}, \[:tenant_id[\],]/)),
             "no migration under #{priv}/migrations indexes #{schema}.#{name} on tenant_id"

      assert Path.wildcard(Path.join([snapshots, "*", "#{schema}.#{name}"])) != [],
             "no snapshot of #{schema}.#{name} under #{snapshots}"
    end
  end

  @doc false
  def assert_crud(resource, samples) do
    a = Test.create_tenant!()
    b = Test.create_tenant!()
    actor = Host.actor([a, b])

    record_a = Samples.create!(resource, a, actor, samples)
    record_b = Samples.create!(resource, b, actor, samples)
    pk = primary_key(resource)
    name = Info.name(resource)

    if Info.cache(resource) do
      assert_received {:resource_changed, ^a, ^name, _key},
                      "#{inspect(resource)} has cache on but did not tell the host of a write"
    else
      refute_received {:resource_changed, _, ^name, _},
                      "#{inspect(resource)} has cache off but told the host of a write"
    end

    assert Enum.map(read!(resource, a, actor), &Map.get(&1, pk))
           |> Enum.member?(Map.get(record_a, pk))

    refute Enum.map(read!(resource, a, actor), &Map.get(&1, pk))
           |> Enum.member?(Map.get(record_b, pk))

    refute Enum.map(read!(resource, b, actor), &Map.get(&1, pk))
           |> Enum.member?(Map.get(record_a, pk))

    if update = Expose.primary_action(resource, :update) do
      record_a
      |> Ash.Changeset.for_update(update.name, update_input(resource, update, samples),
        tenant: a,
        actor: actor
      )
      |> Ash.update!()
    end

    if destroy = Expose.primary_action(resource, :destroy) do
      record_a
      |> Ash.Changeset.for_destroy(destroy.name, %{}, tenant: a, actor: actor)
      |> Ash.destroy!()

      refute Enum.map(read!(resource, a, actor), &Map.get(&1, pk))
             |> Enum.member?(Map.get(record_a, pk))
    end

    versions =
      resource
      |> Module.concat(Version)
      |> Ash.Query.filter(version_source_id == ^Map.get(record_a, pk))
      |> Ash.read!(tenant: a, authorize?: false)

    assert versions != [], "#{inspect(resource)}: no version rows were written"
    assert Enum.all?(versions, &(&1.actor_id == actor.id)), "a version row lacks the actor's id"
    assert Enum.all?(versions, &(&1.tenant_id == a))
  end

  @doc false
  def assert_access(resource, samples) do
    tenant = Test.create_tenant!()
    admin = Host.actor([tenant])
    viewer = Host.actor([tenant], :viewer)
    stranger = Host.actor([Test.create_tenant!()])
    create = Expose.primary_action(resource, :create)

    input = Samples.input_with_parents!(resource, tenant, admin, samples)

    for actor <- [viewer, stranger] do
      assert {:error, %Ash.Error.Forbidden{}} =
               resource
               |> Ash.Changeset.for_create(create.name, input, tenant: tenant, actor: actor)
               |> Ash.create()
    end

    # The same input, parents included: a sample with a fixed key can exist
    # once per tenant.
    record =
      resource
      |> Ash.Changeset.for_create(create.name, input, tenant: tenant, actor: admin)
      |> Ash.create!()

    assert read!(resource, tenant, viewer) != [], "a member without tenant_admin cannot read"

    Host.put_licensed(false)

    try do
      assert unreadable?(resource, tenant, admin), "an unlicensed host can still read"

      if destroy = Expose.primary_action(resource, :destroy) do
        assert :ok =
                 record
                 |> Ash.Changeset.for_destroy(destroy.name, %{}, tenant: tenant, actor: admin)
                 |> Ash.destroy()
      end
    after
      Host.put_licensed(true)
    end
  end

  @doc false
  def assert_tenant_references(resource, samples) do
    for rel <- Ash.Resource.Info.relationships(resource),
        rel.type == :belongs_to,
        Info.resource?(rel.destination) do
      a = Test.create_tenant!()
      b = Test.create_tenant!()
      actor = Host.actor([a, b])

      # The target in tenant B, the referencing record in tenant A.
      target = Samples.create!(rel.destination, b, actor, samples)
      # Its own parents once: a sample with a fixed key exists once per tenant.
      own_input = Samples.input_with_parents!(resource, a, actor, samples)
      target_id = Map.fetch!(target, rel.destination_attribute)
      input = Map.put(own_input, rel.source_attribute, target_id)
      create = Expose.primary_action(resource, :create)

      assert {:error, %Ash.Error.Invalid{} = error} =
               resource
               |> Ash.Changeset.for_create(create.name, input, tenant: a, actor: actor)
               |> Ash.create(),
             "#{inspect(resource)}: #{rel.name} took another tenant's record"

      assert_on_field(error, rel.source_attribute)

      # The same through an update of a record of tenant A.
      if update = Expose.primary_action(resource, :update) do
        if rel.source_attribute in update.accept do
          record =
            resource
            |> Ash.Changeset.for_create(create.name, own_input, tenant: a, actor: actor)
            |> Ash.create!()

          assert {:error, %Ash.Error.Invalid{} = error} =
                   record
                   |> Ash.Changeset.for_update(update.name, %{rel.source_attribute => target_id},
                     tenant: a,
                     actor: actor
                   )
                   |> Ash.update(),
                 "#{inspect(resource)}: an update of #{rel.name} took another tenant's record"

          assert_on_field(error, rel.source_attribute)
        end
      end
    end
  end

  defp assert_on_field(error, attribute) do
    fields = for %{field: field} <- error.errors, do: field
    assert attribute in fields, "the refusal is not on #{attribute}: #{inspect(error)}"
  end

  defp read!(resource, tenant, actor) do
    action = Expose.primary_action(resource, :read)
    resource |> Ash.Query.for_read(action.name, %{}, tenant: tenant, actor: actor) |> Ash.read!()
  end

  defp unreadable?(resource, tenant, actor) do
    action = Expose.primary_action(resource, :read)

    case resource
         |> Ash.Query.for_read(action.name, %{}, tenant: tenant, actor: actor)
         |> Ash.read() do
      {:ok, []} -> true
      {:error, %Ash.Error.Forbidden{}} -> true
      _ -> false
    end
  end

  # A changed value where one can be written without breaking a constraint:
  # a plain string attribute the update accepts; otherwise an empty update.
  defp update_input(resource, update, samples) do
    identity_keys = resource |> Ash.Resource.Info.identities() |> Enum.flat_map(& &1.keys)

    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.find(fn attr ->
      attr.name in update.accept and attr.type in [Ash.Type.String, Ash.Type.CiString] and
        attr.name not in identity_keys and is_nil((attr.constraints || [])[:match]) and
        not Map.has_key?(Map.get(samples, resource, %{}), attr.name)
    end)
    |> case do
      nil -> %{}
      attr -> %{attr.name => "updated"}
    end
  end

  defp primary_key(resource), do: hd(Ash.Resource.Info.primary_key(resource))
end
