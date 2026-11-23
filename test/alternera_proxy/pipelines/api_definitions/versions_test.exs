defmodule AlterneraProxy.Pipelines.ApiDefinitions.VersionsTest do
  @moduledoc """
  Released versions of API definitions and schema libraries
  (`ApiDefinitions.Versions`): what a release holds, the dependencies it
  takes, what a link's range reads, and what a pipeline release refuses.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Plugin.Provisional.JsonSchema
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"
  @address %{"type" => "object", "required" => ["city"]}
  @order %{
    "type" => "object",
    "required" => ["sku"],
    "properties" => %{"ship_to" => %{"$ref" => "registry:common/Address"}}
  }

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    ctx = %{tenant: tenant, user: user}
    schema!(ctx, "common/Address", @address)
    schema!(ctx, "shop/Order", @order)

    {:ok, ctx}
  end

  defp opts(ctx), do: [actor: ctx.user, tenant: ctx.tenant.id]

  defp schema!(ctx, name, body) do
    {:ok, schema} = Schema.create(%{tenant_id: ctx.tenant.id, name: name, body: body}, opts(ctx))
    schema
  end

  defp by_namespace!(ctx, namespace) do
    {:ok, definitions} = ApiDefinition.list_for_tenant(ctx.tenant.id, opts(ctx))
    Enum.find(definitions, &(&1.namespace == namespace))
  end

  @paths %{
    "/orders" => %{
      "post" => %{
        "requestBody" => %{
          "required" => true,
          "content" => %{"application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}}
        },
        "responses" => %{"201" => %{"description" => "created"}}
      }
    }
  }

  defp shop!(ctx, dependencies) do
    document =
      %{"openapi" => "3.1.0", "info" => %{"title" => "Shop", "version" => "1"}, "paths" => @paths}
      |> then(
        &if(dependencies, do: Map.put(&1, "x-alternera-dependencies", dependencies), else: &1)
      )

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          base_path: "/v1",
          document: document
        },
        opts(ctx)
      )

    definition
  end

  defp release!(ctx, definition, version) do
    {:ok, release} =
      Versions.release(ctx.tenant.id, definition.id, version, actor: ctx.user, notes: "n")

    release
  end

  defp step(settings),
    do: %{"id" => "check", "plugin" => "validate_api", "settings" => settings}

  defp prepared(steps, identity) do
    %{id: "p", name: "p", on_receive: steps, on_send: [], on_error: []}
    |> Runner.prepare_pipeline(Map.merge(%{pipeline_id: "p", pipeline_name: "p"}, identity))
    |> inspect(limit: :infinity, printable_limit: :infinity)
  end

  describe "a release" do
    test "of a library holds its namespace's schemas", ctx do
      common = by_namespace!(ctx, "common")
      release = release!(ctx, common, "1.0.0")

      assert release.version == "1.0.0"
      assert release.notes == "n"
      assert release.released_by_id == ctx.user.id
      assert %{"common/Address" => %{"revision" => 1, "body" => @address}} = release.schemas
      assert release.dependencies == %{}
    end

    test "refuses a schema of another namespace its document does not depend on", ctx do
      shop = shop!(ctx, nil)

      assert {:error, message} = Versions.release(ctx.tenant.id, shop.id, "1.0.0")
      assert message =~ "common/Address"
      assert message =~ "x-alternera-dependencies"
    end

    test "takes another namespace's schemas from the release it depends on", ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      release!(ctx, common, "1.1.0")
      release!(ctx, common, "2.0.0")
      shop = shop!(ctx, %{"common" => "^1.0"})

      release = release!(ctx, shop, "1.0.0")

      assert release.dependencies == %{"common" => "1.1.0"}
      assert Map.keys(release.schemas) |> Enum.sort() == ["common/Address", "shop/Order"]
      assert release.base_path == "/v1"
      assert release.revision == shop.revision
    end

    test "a version given with spaces around it is the same version", ctx do
      common = by_namespace!(ctx, "common")
      assert release!(ctx, common, " 1.0.0 ").version == "1.0.0"

      assert {:error, message} = Versions.release(ctx.tenant.id, common.id, "1.0.0 ")
      assert message =~ "released already"
    end

    test "refuses a draft dependency, one that matches nothing, a taken or bad version", ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")

      draft = shop!(ctx, %{"common" => "draft"})
      assert {:error, message} = Versions.release(ctx.tenant.id, draft.id, "1.0.0")
      assert message =~ "common says draft"

      {:ok, none} =
        ApiDefinition.update(
          draft,
          %{document: Map.put(draft.document, "x-alternera-dependencies", %{"common" => "^3"})},
          opts(ctx)
        )

      assert {:error, message} = Versions.release(ctx.tenant.id, none.id, "1.0.0")
      assert message =~ "no release of common matches ^3"

      assert {:error, message} = Versions.release(ctx.tenant.id, common.id, "1.0.0")
      assert message =~ "released already"

      assert {:error, message} = Versions.release(ctx.tenant.id, common.id, "1.0")
      assert message =~ "not a version"
    end

    test "never changes after the stored schema and definition do", ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release!(ctx, shop, "1.0.0")

      {:ok, address} = Schema.get_by_name(ctx.tenant.id, "common/Address", opts(ctx))
      {:ok, _saved} = Schema.update(address, %{body: %{"type" => "string"}}, opts(ctx))

      {:ok, release} = Versions.resolve(ctx.tenant.id, shop.id, "^1", :newest)
      assert release.schemas["common/Address"]["body"] == @address
    end
  end

  describe "what a release now changes since an earlier one" do
    defp changes(ctx, definition, release) do
      {:ok, definition} = Ash.get(ApiDefinition, definition.id, opts(ctx))
      {:ok, attrs} = Versions.contents(ctx.tenant.id, definition)
      Versions.changes_since(release, attrs)
    end

    test "is nothing right after the release", ctx do
      common = by_namespace!(ctx, "common")
      release = release!(ctx, common, "1.0.0")

      assert changes(ctx, common, release) == []
    end

    test "names a schema of the namespace changed in the registry, though the revision stays",
         ctx do
      common = by_namespace!(ctx, "common")
      release = release!(ctx, common, "1.0.0")

      {:ok, address} = Schema.get_by_name(ctx.tenant.id, "common/Address", opts(ctx))
      {:ok, _saved} = Schema.update(address, %{body: %{"type" => "string"}}, opts(ctx))
      schema!(ctx, "common/Phone", %{"type" => "string"})

      {:ok, stored} = Ash.get(ApiDefinition, common.id, opts(ctx))
      assert stored.revision == release.revision

      assert changes(ctx, common, release) == [
               {:schema, "common/Address", 1, 2},
               {:schema, "common/Phone", nil, 1}
             ]

      assert Enum.map(changes(ctx, common, release), &Versions.describe_change/1) == [
               "schema common/Address changed (revision 1 → 2)",
               "schema common/Phone added (revision 1)"
             ]
    end

    test "names a dependency's new release and the schema it brings", ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release = release!(ctx, shop, "1.0.0")

      {:ok, address} = Schema.get_by_name(ctx.tenant.id, "common/Address", opts(ctx))
      {:ok, _saved} = Schema.update(address, %{body: %{"type" => "string"}}, opts(ctx))
      release!(ctx, common, "1.1.0")

      assert changes(ctx, shop, release) == [
               {:schema, "common/Address", 1, 2},
               {:dependency, "common", "1.0.0", "1.1.0"}
             ]
    end

    test "names the definition's document and base path", ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release = release!(ctx, shop, "1.0.0")

      {:ok, shop} = ApiDefinition.update(shop, %{base_path: "/v2"}, opts(ctx))
      assert changes(ctx, shop, release) == [{:base_path, "/v1", "/v2"}]

      document = put_in(shop.document, ["info", "title"], "Shop v2")
      {:ok, shop} = ApiDefinition.update(shop, %{document: document}, opts(ctx))

      assert changes(ctx, shop, release) == [
               {:document, release.revision, shop.revision},
               {:base_path, "/v1", "/v2"}
             ]

      assert Versions.describe_change({:document, 1, 3}) == "document changed (revision 1 → 3)"
    end

    test "is nothing after a change is saved back as it was", ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release = release!(ctx, shop, "1.0.0")

      # A schema of the namespace changed and then saved back: revision 3
      # holds the body revision 1 did.
      {:ok, order} = Schema.get_by_name(ctx.tenant.id, "shop/Order", opts(ctx))

      {:ok, order} =
        Schema.update(order, %{body: %{@order | "required" => ["sku", "qty"]}}, opts(ctx))

      assert changes(ctx, shop, release) == [{:schema, "shop/Order", 1, 2}]
      {:ok, order} = Schema.update(order, %{body: @order}, opts(ctx))
      assert order.revision == 3

      # And the document, likewise.
      original = shop.document
      changed = put_in(original, ["info", "title"], "Shop v2")
      {:ok, shop} = ApiDefinition.update(shop, %{document: changed}, opts(ctx))
      {:ok, shop} = ApiDefinition.update(shop, %{document: original}, opts(ctx))
      assert shop.revision > release.revision

      assert changes(ctx, shop, release) == []
    end
  end

  describe "a registry reference under a response named default" do
    # `responses.default` is a Response object, not the JSON Schema data
    # keyword; a media type's `examples` is data. The Seller document of
    # the store simulation wrote its error schema inline there, and its
    # release held none.
    @error %{"type" => "object", "required" => ["message"]}

    setup ctx do
      schema!(ctx, "common/Error", @error)
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      :ok
    end

    defp seller_document(error_ref) do
      json = fn schema -> %{"content" => %{"application/json" => %{"schema" => schema}}} end

      %{
        "openapi" => "3.1.0",
        "info" => %{"title" => "Seller", "version" => "1"},
        "x-alternera-dependencies" => %{"common" => "^1"},
        "paths" => %{
          "/listings" => %{
            "get" => %{
              "responses" => %{
                "200" =>
                  %{"description" => "ok"}
                  |> Map.merge(json.(%{"type" => "array"}))
                  |> put_in(
                    ["content", "application/json", "example"],
                    %{"$ref" => "registry:common/Example"}
                  ),
                "default" => Map.merge(%{"description" => "error"}, json.(%{"$ref" => error_ref}))
              }
            }
          }
        }
      }
    end

    defp seller(ctx, error_ref) do
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Seller",
          namespace: "seller",
          hosts: [@host],
          base_path: "/seller",
          document: seller_document(error_ref)
        },
        opts(ctx)
      )
    end

    test "is in the release's schemas, and the step resolves it", ctx do
      {:ok, seller} = seller(ctx, "registry:common/Error")
      release = release!(ctx, seller, "1.0.0")

      assert release.schemas == %{"common/Error" => %{"revision" => 1, "body" => @error}}

      prepared =
        prepared(
          [step(%{"api_definition" => "Seller", "api_definition_version" => "^1"})],
          %{tenant_id: ctx.tenant.id, schemas: :newest}
        )

      assert prepared =~ ~s(version: "1.0.0")
      refute prepared =~ "no schema named"
      assert prepared =~ ~s("$id" => "registry:common/Error")
    end

    test "is refused on save when the registry does not hold it", ctx do
      assert {:error, error} = seller(ctx, "registry:common/Gone")
      assert Exception.message(error) =~ "refers to schemas that do not exist: common/Gone"
    end

    test "holds the schema's delete", ctx do
      {:ok, _seller} = seller(ctx, "registry:common/Error")
      {:ok, error} = Schema.get_by_name(ctx.tenant.id, "common/Error", opts(ctx))

      assert {:error, refused} = Schema.destroy(error, opts(ctx))
      assert Exception.message(refused) =~ "API definition Seller"
    end

    test "standing in for the response itself is refused on save", ctx do
      document =
        put_in(
          seller_document("registry:common/Error"),
          ["paths", "/listings", "get", "responses", "default"],
          %{"$ref" => "registry:common/Error"}
        )

      assert {:error, error} =
               ApiDefinition.create(
                 %{
                   tenant_id: ctx.tenant.id,
                   name: "Seller",
                   namespace: "seller",
                   hosts: [@host],
                   document: document
                 },
                 opts(ctx)
               )

      assert Exception.message(error) =~
               "refers to the schema registry in place of a response (common/Error)"
    end
  end

  describe "a Validate API definition step with a version" do
    setup ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release!(ctx, shop, "1.0.0")
      {:ok, shop: shop}
    end

    test "reads the release its range picks; draft reads the stored one", ctx do
      {:ok, _saved} = ApiDefinition.update(ctx.shop, %{base_path: "/v2"}, opts(ctx))
      identity = %{tenant_id: ctx.tenant.id, schemas: :newest}

      released =
        prepared(
          [step(%{"api_definition" => "Shop", "api_definition_version" => "^1"})],
          identity
        )

      assert released =~ ~s(base_path: "/v1")
      assert released =~ ~s(version: "1.0.0")

      draft =
        prepared(
          [step(%{"api_definition" => "Shop", "api_definition_version" => "draft"})],
          identity
        )

      assert draft =~ ~s(base_path: "/v2")
    end

    test "fails for a range no release matches, and a save refuses it", ctx do
      settings = %{"api_definition" => "Shop", "api_definition_version" => "^2"}

      assert prepared([step(settings)], %{tenant_id: ctx.tenant.id, schemas: :newest}) =~
               "no release of Shop matches ^2"

      assert [{:before, message}] =
               StepSettings.step_errors(%{before: [step(settings)]}, ctx.tenant.id, false)

      assert message =~ "api_definition_version: no release of Shop matches ^2"

      bad = %{"api_definition" => "Shop", "api_definition_version" => "one"}

      assert [{:before, message}] =
               StepSettings.step_errors(%{before: [step(bad)]}, ctx.tenant.id, false)

      assert message =~ "not a version range"
    end

    test "under release control live traffic sees releases made before the active one went live",
         ctx do
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      settings = %{"api_definition" => "Shop", "api_definition_version" => "^1"}
      live = %{tenant_id: ctx.tenant.id, schemas: :live}

      # Prepared before 1.1.0 is released, activated after: it goes live
      # with the releases there are then.
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, [])

      {:ok, _saved} = ApiDefinition.update(ctx.shop, %{base_path: "/v9"}, opts(ctx))
      shop = by_namespace!(ctx, "shop")
      release!(ctx, shop, "1.1.0")

      assert prepared([step(settings)], live) =~ ~s(version: "1.0.0")

      assert prepared([step(settings)], %{tenant_id: ctx.tenant.id, schemas: :newest}) =~
               ~s(version: "1.1.0")

      {:ok, _active} = Releases.activate(ctx.tenant, ready.id, ctx.user)

      assert prepared([step(settings)], live) =~ ~s(version: "1.1.0")
    end
  end

  describe "a registry reference with a version" do
    setup ctx do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release!(ctx, shop, "1.0.0")
      :ok
    end

    test "reads the release's body, and the ones it reaches as that release holds them", ctx do
      {:ok, address} = Schema.get_by_name(ctx.tenant.id, "common/Address", opts(ctx))
      {:ok, _saved} = Schema.update(address, %{body: %{"type" => "string"}}, opts(ctx))

      lookup = SchemaRegistry.lookup(ctx.tenant.id, :newest)
      versioned = %{"$ref" => "registry:shop/Order@^1"}

      assert {:ok, resolved} = Closure.resolve(versioned, lookup)
      assert :ok = JsonSchema.validate(resolved, %{"sku" => "a", "ship_to" => %{"city" => "x"}})
      assert {:error, _errors} = JsonSchema.validate(resolved, %{"sku" => "a", "ship_to" => "x"})

      # Without a version the stored bodies count: Address is a string now.
      assert {:ok, stored} = Closure.resolve(%{"$ref" => "registry:shop/Order"}, lookup)
      assert :ok = JsonSchema.validate(stored, %{"sku" => "a", "ship_to" => "x"})
    end

    test "names a range no release matches", ctx do
      lookup = SchemaRegistry.lookup(ctx.tenant.id, :newest)

      assert {:error, message} =
               Closure.resolve(%{"$ref" => "registry:shop/Order@^4"}, lookup)

      assert message =~ "no release of shop matches ^4"
    end
  end

  describe "a pipeline release" do
    defp pipeline!(ctx, settings) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Create order",
          host_pattern: @host,
          priority: 100,
          conditions: [],
          before: [step(settings)],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        opts(ctx)
      )
      |> Ash.create(tenant: ctx.tenant.id)
    end

    defp released_shop!(ctx) do
      common = by_namespace!(ctx, "common")
      release!(ctx, common, "1.0.0")
      shop = shop!(ctx, %{"common" => "^1"})
      release!(ctx, shop, "1.0.0")
      shop
    end

    defp update_steps!(pipeline, settings, ctx) do
      pipeline
      |> Ash.Changeset.for_update(:update, %{before: [step(settings)]}, opts(ctx))
      |> Ash.update!()
    end

    test "refuses a step whose API has no Active version, or that reads the draft", ctx do
      shop = released_shop!(ctx)
      {:ok, pipeline} = pipeline!(ctx, %{"api_definition" => "Shop"})

      assert {:error, error} = Releases.create(ctx.tenant.id, ctx.user, [])
      assert Exception.message(error) =~ "a release uses released API versions only"

      assert Exception.message(error) =~
               "Create order: step check: Shop has no Active version"

      {:ok, _shop} = ApiDefinition.make_active(shop, "1.0.0", opts(ctx))
      assert {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, [])
      assert release.api_versions == %{shop.id => "1.0.0"}

      update_steps!(
        pipeline,
        %{"api_definition" => "Shop", "api_definition_version" => "draft"},
        ctx
      )

      assert {:error, error} = Releases.create(ctx.tenant.id, ctx.user, [])
      assert Exception.message(error) =~ "api_definition Shop reads the draft"

      # A range of the step's own picks a release, and passes.
      update_steps!(
        pipeline,
        %{"api_definition" => "Shop", "api_definition_version" => "^1"},
        ctx
      )

      assert {:ok, _release} = Releases.create(ctx.tenant.id, ctx.user, [])
    end

    test "turning release control on is not refused, and serves what was served", ctx do
      shop!(ctx, nil)
      {:ok, _pipeline} = pipeline!(ctx, %{"api_definition" => "Shop"})

      assert {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      live = %{tenant_id: ctx.tenant.id, schemas: :live}
      assert prepared([step(%{"api_definition" => "Shop"})], live) =~ ~s(base_path: "/v1")
    end

    test "a ready release keeps the versions it recorded; Activate puts them live", ctx do
      shop = released_shop!(ctx)
      {:ok, shop} = ApiDefinition.make_active(shop, "1.0.0", opts(ctx))
      {:ok, _pipeline} = pipeline!(ctx, %{"api_definition" => "Shop"})
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, [])

      {:ok, _saved} = ApiDefinition.update(shop, %{base_path: "/v2"}, opts(ctx))
      release!(ctx, by_namespace!(ctx, "shop"), "1.1.0")
      {:ok, _shop} = ApiDefinition.make_active(by_namespace!(ctx, "shop"), "1.1.0", opts(ctx))

      assert {:ok, active} = Releases.activate(tenant, ready.id, ctx.user)
      assert active.api_versions == %{shop.id => "1.0.0"}

      live = %{tenant_id: ctx.tenant.id, schemas: :live}
      settings = %{"api_definition" => "Shop"}
      assert prepared([step(settings)], live) =~ ~s(version: "1.0.0")

      # The next release takes 1.1.0; preview traffic and tests read the draft.
      assert {:ok, next} = Releases.create(ctx.tenant.id, ctx.user, [])
      assert next.api_versions == %{shop.id => "1.1.0"}
      assert {:ok, _active} = Releases.activate(tenant, next.id, ctx.user)
      assert prepared([step(settings)], live) =~ ~s(version: "1.1.0")

      newest = %{tenant_id: ctx.tenant.id, schemas: :newest}
      assert prepared([step(settings)], newest) =~ ~s(base_path: "/v2")
      refute prepared([step(settings)], newest) =~ ~s(version: "1.1.0")

      # A preview aimed at a ready release reads what it recorded.
      aimed = Map.put(newest, :api_versions, %{shop.id => "1.0.0"})
      assert prepared([step(settings)], aimed) =~ ~s(version: "1.0.0")

      # A rollback goes back to what the older release recorded.
      assert {:ok, back} = Releases.roll_back(ctx.tenant.id, active.id, ctx.user)
      assert back.api_versions == %{shop.id => "1.0.0"}
      assert prepared([step(settings)], live) =~ ~s(version: "1.0.0")
    end

    test "without release control live traffic reads the Active version at once", ctx do
      shop = released_shop!(ctx)
      {:ok, _saved} = ApiDefinition.update(shop, %{base_path: "/v2"}, opts(ctx))
      live = %{tenant_id: ctx.tenant.id, schemas: :live}
      settings = %{"api_definition" => "Shop"}

      # No Active version yet: the definition as stored.
      assert prepared([step(settings)], live) =~ ~s(base_path: "/v2")

      {:ok, _shop} = ApiDefinition.make_active(by_namespace!(ctx, "shop"), "1.0.0", opts(ctx))
      assert prepared([step(settings)], live) =~ ~s(version: "1.0.0")
    end

    test "Make active takes one of the definition's releases only", ctx do
      shop = released_shop!(ctx)

      assert {:error, error} = ApiDefinition.make_active(shop, "2.0.0", opts(ctx))
      assert Exception.message(error) =~ "Shop has no release 2.0.0"

      assert {:error, _error} = ApiDefinition.make_active(shop, nil, opts(ctx))

      assert {:ok, %{active_version: "1.0.0"}} =
               ApiDefinition.make_active(shop, "1.0.0", opts(ctx))

      # What is stored is the release's version exactly.
      shop = by_namespace!(ctx, "shop")

      assert {:ok, %{active_version: "1.0.0"} = made} =
               ApiDefinition.make_active(shop, " 1.0.0 ", opts(ctx))

      # Not a save: an editor's Save made against the row as read still goes.
      assert made.updated_at == shop.updated_at
      assert by_namespace!(ctx, "shop").updated_at == shop.updated_at

      assert {:ok, _saved} =
               ApiDefinition.update(
                 shop,
                 %{description: "Still mine", expected_updated_at: shop.updated_at},
                 opts(ctx)
               )
    end

    test "a ready release that recorded no versions takes the Active ones on activation", ctx do
      shop = released_shop!(ctx)
      {:ok, shop} = ApiDefinition.make_active(shop, "1.0.0", opts(ctx))
      {:ok, _pipeline} = pipeline!(ctx, %{"api_definition" => "Shop"})
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, [])

      # As a release made before releases recorded their API versions.
      Repo.query!("UPDATE pipeline_releases SET api_versions = NULL WHERE id = $1", [
        Ecto.UUID.dump!(ready.id)
      ])

      assert {:ok, active} = Releases.activate(tenant, ready.id, ctx.user)
      assert active.api_versions == %{shop.id => "1.0.0"}
    end

    test "a pipeline added to a ready release reads its versions, or the Active one", ctx do
      shop = released_shop!(ctx)
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)

      {:ok, other} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "Other",
            host_pattern: @host,
            priority: 80,
            conditions: [],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          opts(ctx)
        )
        |> Ash.create(tenant: ctx.tenant.id)

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [other.id])
      assert ready.api_versions == %{}

      {:ok, linked} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "Linked",
            host_pattern: @host,
            priority: 90,
            conditions: [],
            before: [step(%{"api_definition" => "Shop"})],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          opts(ctx)
        )
        |> Ash.create(tenant: ctx.tenant.id)

      assert {:error, error} =
               Releases.change_selection(ctx.tenant.id, ready.id, ctx.user, add: [linked.id])

      assert Exception.message(error) =~ "Shop has no Active version"

      {:ok, _shop} = ApiDefinition.make_active(shop, "1.0.0", opts(ctx))

      assert {:ok, changed} =
               Releases.change_selection(ctx.tenant.id, ready.id, ctx.user, add: [linked.id])

      assert changed.api_versions == %{shop.id => "1.0.0"}
      assert {:ok, _active} = Releases.activate(tenant, ready.id, ctx.user)
    end

    test "gets the next minor version, or the one given once", ctx do
      assert {:ok, first} = Releases.create(ctx.tenant.id, ctx.user, [])
      assert first.version == "1.0.0"
      assert {:ok, second} = Releases.create(ctx.tenant.id, ctx.user, [])
      assert second.version == "1.1.0"
      assert {:ok, given} = Releases.create(ctx.tenant.id, ctx.user, version: "3.0.1")
      assert given.version == "3.0.1"
      assert Releases.label(given) == "Release 3.0.1"

      assert {:error, error} = Releases.create(ctx.tenant.id, ctx.user, version: "3.0.1")
      assert Exception.message(error) =~ "version 3.0.1 is released already"

      assert {:error, error} = Releases.create(ctx.tenant.id, ctx.user, version: " 3.0.1 ")
      assert Exception.message(error) =~ "version 3.0.1 is released already"

      assert {:error, error} = Releases.create(ctx.tenant.id, ctx.user, version: "3")
      assert Exception.message(error) =~ "not a version"
    end
  end
end
