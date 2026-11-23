defmodule AlterneraProxy.Resource.ExtensionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Sample.Part
  alias AlterneraProxy.Resource.Sample.Thing
  alias AlterneraProxy.Resource.Test
  alias AlterneraProxy.Resource.Test.Host

  setup context, do: Test.checkout(context)

  test "the identity and the DSL section are readable" do
    assert Info.name(Thing) == "sample.thing"
    assert Info.identity(Thing).schema == "resources_sample"
    assert Info.label(Thing) == "Things"
    assert Info.list_fields(Thing) == [:code, :name]
    assert Info.lookup_key(Thing) == :code
    assert Info.expose_mcp(Thing) == [:read, :create]
    assert Info.lookup_key(Part) == nil
    assert Info.expose_api(Part) == []
    assert Info.cache(Thing) == %{ttl_ms: 300_000}
    assert Info.cache(Part) == nil
  end

  test "expose api: writes the json_api type, base and routes" do
    assert AshJsonApi.Resource.Info.type(Thing) == "sample.thing"

    routes =
      Thing
      |> AshJsonApi.Resource.Info.routes()
      |> Enum.map(&{&1.type, &1.method, &1.route, &1.action})
      |> Enum.sort()

    base = "/tenants/:tenant_id/resources/sample/thing"

    assert routes ==
             Enum.sort([
               {:index, :get, base, :alternera_json_api_read},
               {:get, :get, base <> "/:id", :alternera_json_api_read},
               {:post, :post, base, :create},
               {:patch, :patch, base <> "/:id", :update},
               {:delete, :delete, base <> "/:id", :destroy}
             ])

    assert AshJsonApi.Resource.Info.routes(Part) == []
  end

  test "a resource without the cache tells the host nothing" do
    tenant = Test.create_tenant!()
    actor = Host.actor([tenant])

    thing =
      Thing
      |> Ash.Changeset.for_create(:create, %{code: "PARENT", name: "x"}, tenant: tenant, actor: actor)
      |> Ash.create!()

    Part
    |> Ash.Changeset.for_create(:create, %{name: "p", count: 1, thing_id: thing.id},
      tenant: tenant,
      actor: actor
    )
    |> Ash.create!()

    refute_received {:resource_changed, _, "sample.part", _}
  end

  test "with the cache on, every write tells the host which key changed, the old one too" do
    tenant = Test.create_tenant!()
    actor = Host.actor([tenant])

    thing =
      Thing
      |> Ash.Changeset.for_create(:create, %{code: "OLD", name: "x"}, tenant: tenant, actor: actor)
      |> Ash.create!()

    assert_received {:resource_changed, ^tenant, "sample.thing", "OLD"}

    thing =
      thing
      |> Ash.Changeset.for_update(:update, %{code: "NEW"}, tenant: tenant, actor: actor)
      |> Ash.update!()

    assert_received {:resource_changed, ^tenant, "sample.thing", "OLD"}
    assert_received {:resource_changed, ^tenant, "sample.thing", "NEW"}

    :ok = thing |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant, actor: actor) |> Ash.destroy()
    assert_received {:resource_changed, ^tenant, "sample.thing", "NEW"}
  end

  test "a refused write tells the host nothing" do
    tenant = Test.create_tenant!()
    viewer = Host.actor([tenant], :viewer)

    assert {:error, _} =
             Thing
             |> Ash.Changeset.for_create(:create, %{code: "NOPE", name: "x"}, tenant: tenant, actor: viewer)
             |> Ash.create()

    refute_received {:resource_changed, _, _, _}
  end

  test "a package id that breaks the format is refused" do
    assert_raise ArgumentError, ~r/package id "Bad-Id"/, fn ->
      Code.compile_string("""
      defmodule AlterneraProxy.Resource.BadDomain do
        use AlterneraProxy.Resource.Domain, id: "Bad-Id"
      end
      """)
    end
  end

  test "docs: embeds the page, read at compile time, and refuses a missing file" do
    dir = Path.join(System.tmp_dir!(), "alternera_sdk_docs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "user.md"), "---\ntitle: Docs\n---\n\nText.\n")

    [{module, _}] =
      Code.compile_string(
        """
        defmodule AlterneraProxy.Resource.DocsDomain do
          use AlterneraProxy.Resource.Domain, id: "docs_sample", docs: "user.md"
        end
        """,
        Path.join(dir, "domain.ex")
      )

    assert module.__resource_package__().docs =~ "title: Docs"

    assert_raise ArgumentError, ~r/docs: missing.md could not be read/, fn ->
      Code.compile_string(
        """
        defmodule AlterneraProxy.Resource.MissingDocsDomain do
          use AlterneraProxy.Resource.Domain, id: "docs_missing", docs: "missing.md"
        end
        """,
        Path.join(dir, "domain.ex")
      )
    end
  end
end
