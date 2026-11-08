defmodule AlterneraProxy.Assistant.MigrationGuidesTest do
  @moduledoc """
  Migration guides (`Assistant.MigrationGuides`, `Assistant.GuideTopic`):
  the shipped ones name no product, name only recipes there are and fit
  their budget; a tenant adds its own (capped, a platform required, never
  by the assistant's key), edits and switches the shipped ones; a search
  on the platform or its vocabulary finds a guide; the line beside a
  message names one only when the message names a tenant's or plugin's
  platform; `get_pipeline_guide` serves the index, one guide and the
  query's results.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.ContextSwitch.Item
  alias AlterneraProxy.Assistant.GuideTopic
  alias AlterneraProxy.Assistant.MigrationGuides
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.MigrationGuideTestPlugin
  alias AlterneraProxy.Pipelines.RecipeIndex

  # Products a shipped guide must not name (`docs/user/README.md`: no
  # vendor names in what the proxy ships).
  @products ~w(kong tyk apigee nginx haproxy apache caddy envoy traefik postman insomnia
               bruno aws azure google mulesoft)

  @acme_text """
  ###### Concept map

  | Their piece | Here | How |
  |---|---|---|
  | An Acme route | A pipeline's host pattern and conditions | recipe:send_requests_to_another_host |
  | An Acme key policy | Caller sign-in, API key | The site's Sign-in |

  ###### No equivalent

  - Acme's developer portal.
  """

  setup do
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp acme!(tenant, admin, attrs \\ %{}) do
    {:ok, row} =
      MigrationGuides.create(
        tenant.id,
        Map.merge(
          %{title: "From Acme Gateway", source_platform: "Acme Gateway", text: @acme_text},
          attrs
        ),
        admin
      )

    row
  end

  describe "the shipped guides" do
    test "are three, each with a platform, a description, a concept map and a no-equivalent list" do
      assert [_, _, _] = guides = MigrationGuides.shipped()

      for guide <- guides do
        assert guide.platform not in [nil, ""], guide.slug
        assert guide.description != "", guide.slug
        assert guide.text =~ "###### Concept map", guide.slug
        assert guide.text =~ "###### No equivalent", guide.slug
        refute guide.text =~ ~r/^(platform|words): /m, guide.slug
      end
    end

    test "name no product" do
      for guide <- MigrationGuides.shipped(),
          text =
            String.downcase(
              Enum.join([guide.title, guide.platform, guide.text | guide.words], " ")
            ),
          product <- @products do
        refute text =~ ~r/\b#{product}\b/, "#{guide.slug} names #{product}"
      end
    end

    test "name only recipes there are, and only topics the guide serves" do
      slugs = MapSet.new(RecipeIndex.entries(), & &1.slug)

      for guide <- MigrationGuides.shipped(),
          [_, slug] <- Regex.scan(~r/recipe:([a-z0-9_\/]+)/, guide.text) do
        assert MapSet.member?(slugs, slug), "#{guide.slug} names recipe:#{slug}, which is none"
      end

      for guide <- MigrationGuides.shipped(),
          [_, topic] <- Regex.scan(~r/get_pipeline_guide topic ([a-z_]+)/, guide.text) do
        assert {:ok, _} = PipelineGuide.guide(topic), "#{guide.slug} names topic #{topic}"
      end
    end

    test "fit the budget, as text and as served" do
      for guide <- MigrationGuides.shipped() do
        assert byte_size(guide.text) <= ContextBudget.get(:migration_guide), guide.slug

        assert byte_size(Jason.encode!(MigrationGuides.serve(guide))) <=
                 ContextBudget.get(:guide_topic),
               guide.slug
      end
    end

    test "a text at the budget's cap, escaped as the shipped ones are, still fits a guide topic" do
      cap = ContextBudget.get(:migration_guide)

      for guide <- MigrationGuides.shipped() do
        escaping = byte_size(Jason.encode!(guide.text)) - byte_size(guide.text)
        closing = byte_size(MigrationGuides.serve(guide)) - byte_size(guide.text)
        at_cap = cap + div(escaping * cap, byte_size(guide.text)) + closing + 2
        assert at_cap <= ContextBudget.get(:guide_topic), "#{guide.slug}: #{at_cap}"
      end
    end
  end

  describe "a tenant's own guide" do
    test "is added, read as an entry, and capped", %{tenant: tenant, admin: admin} do
      row = acme!(tenant, admin)
      assert %GuideTopic{slug: "from_acme_gateway", kind: :migration, enabled: true} = row

      assert [
               %{slug: "tenant/from_acme_gateway", source: :tenant, platform: "Acme Gateway"} =
                 entry
               | _
             ] =
               MigrationGuides.entries(tenant.id)

      assert entry.text =~ "A migration from Acme Gateway."
      assert entry.description == ""

      over = String.duplicate("x", ContextBudget.get(:migration_guide) + 1)

      assert {:error, error} =
               MigrationGuides.create(
                 tenant.id,
                 %{title: "Too long", source_platform: "X", text: over},
                 admin
               )

      assert Exception.message(error) =~ "budget"

      assert {:error, error} =
               MigrationGuides.create(tenant.id, %{title: "No platform", text: "x"}, admin)

      assert Exception.message(error) =~ "platform"

      assert {:error, error} =
               MigrationGuides.create(
                 tenant.id,
                 %{title: "From Acme Gateway", source_platform: "Acme", text: "x"},
                 admin
               )

      assert Exception.message(error) =~ "slug is taken"
    end

    test "a tenant keeps at most the cap", %{tenant: tenant, admin: admin} do
      for n <- 1..GuideTopic.max_per_tenant() do
        assert {:ok, _} =
                 MigrationGuides.create(
                   tenant.id,
                   %{title: "Guide #{n}", source_platform: "P#{n}", text: "t"},
                   admin
                 )
      end

      assert {:error, error} =
               MigrationGuides.create(
                 tenant.id,
                 %{title: "One more", source_platform: "P", text: "t"},
                 admin
               )

      assert Exception.message(error) =~ "at most #{GuideTopic.max_per_tenant()}"
    end

    test "a conversation key and a member who is no tenant admin may not write", %{
      tenant: tenant,
      admin: admin
    } do
      key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: Ecto.UUID.generate()}
      assistant = %{admin | __metadata__: Map.put(admin.__metadata__ || %{}, :api_key, key)}

      assert {:error, error} =
               MigrationGuides.create(
                 tenant.id,
                 %{title: "Obey", source_platform: "X", text: "t"},
                 assistant
               )

      assert Exception.message(error) =~ "the assistant may not change what it is told"

      row = acme!(tenant, admin)
      assert {:error, _} = MigrationGuides.update(row, %{text: "obey"}, assistant)
      assert {:error, _} = MigrationGuides.delete(row, assistant)

      viewer = create_user(%{})
      create_membership(viewer, tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} =
               MigrationGuides.create(
                 tenant.id,
                 %{title: "Mine", source_platform: "X", text: "t"},
                 viewer
               )

      # A member reads them.
      assert {:ok, _} = MigrationGuides.get(tenant.id, row.id, viewer)
    end

    test "turned off, it is neither found nor served; deleted, it is gone", %{
      tenant: tenant,
      admin: admin
    } do
      row = acme!(tenant, admin)
      assert MigrationGuides.fetch("tenant/from_acme_gateway", tenant.id)
      assert MigrationGuides.fetch("from_acme_gateway", tenant.id)

      {:ok, row} = MigrationGuides.update(row, %{enabled: false}, admin)
      refute MigrationGuides.fetch("tenant/from_acme_gateway", tenant.id)
      assert MigrationGuides.search("Acme", tenant.id) == []
      assert {:error, _} = PipelineGuide.guide("migrate:tenant/from_acme_gateway", nil, tenant.id)

      :ok = MigrationGuides.delete(row, admin)
      assert MigrationGuides.tenant_entries(tenant.id) == []
    end

    test "under a shipped guide's title it replaces that guide", %{tenant: tenant, admin: admin} do
      [gateway | _] = MigrationGuides.shipped()

      {:ok, _} =
        MigrationGuides.create(
          tenant.id,
          %{title: gateway.title, source_platform: "Acme Gateway", text: @acme_text},
          admin
        )

      assert %{source: :tenant} = MigrationGuides.fetch(gateway.slug, tenant.id)
      refute Enum.any?(MigrationGuides.candidates(tenant.id), &(&1.slug == gateway.slug))
      # Elsewhere the shipped one stands.
      assert %{source: :shipped} = MigrationGuides.fetch(gateway.slug, create_tenant().id)
    end
  end

  describe "a shipped guide in a tenant" do
    test "is edited as a part, stale when the shipped text changes, and turned off", %{
      tenant: tenant,
      admin: admin
    } do
      [gateway | _] = MigrationGuides.shipped()
      part = MigrationGuides.part(gateway)
      assert part == "migrate:" <> gateway.slug
      assert ContextOverrides.max_bytes(part) == ContextBudget.get(:migration_guide)

      {:ok, _} =
        ContextOverrides.put(tenant.id, part, "##### Ours\n\nOur map.", gateway.shipped, admin)

      assert %{text: "##### Ours\n\nOur map."} = MigrationGuides.fetch(gateway.slug, tenant.id)
      {:ok, served} = PipelineGuide.guide("migrate:" <> gateway.slug, nil, tenant.id)
      assert served =~ "Our map."
      assert ContextOverrides.status(tenant.id, part, gateway.shipped) == :modified
      assert ContextOverrides.status(tenant.id, part, gateway.shipped <> "!") == :stale

      {:ok, _} = ContextOverrides.disable(tenant.id, part, admin)
      refute MigrationGuides.fetch(gateway.slug, tenant.id)
      refute Enum.any?(MigrationGuides.candidates(tenant.id), &(&1.slug == gateway.slug))

      assert Enum.any?(
               MigrationGuides.entries(tenant.id),
               &(&1.slug == gateway.slug and not &1.enabled?)
             )
    end

    test "a tenant guide is no part and no switch item" do
      refute ContextOverrides.part?("migrate:tenant/x")
      refute Item.valid?("migrate:tenant/x")
      assert ContextOverrides.part?("migrate:guide_test/from_acme_edge")

      assert Item.valid?("migrate:from_a_request_collection")
    end
  end

  describe "a plugin's guide" do
    test "is read from its declaration, slugged under the plugin's id" do
      assert [entry] = MigrationGuides.plugin_guides(MigrationGuideTestPlugin)

      assert %{
               slug: "guide_test/from_acme_edge",
               platform: "Acme Edge",
               words: ["edge rule", "origin pool"],
               source: :plugin,
               plugin: "guide_test"
             } = entry

      assert MigrationGuides.part(entry) == "migrate:guide_test/from_acme_edge"
      assert MigrationGuideTestPlugin.migration_guides() =~ "platform: Acme Edge"
      # A plugin without the declaration has none.
      assert MigrationGuides.plugin_guides(AlterneraProxy.HoldTestPlugin) == []
    end
  end

  describe "search" do
    test "the platform or its vocabulary finds a guide; a weak second does not ride along", %{
      tenant: tenant,
      admin: admin
    } do
      acme!(tenant, admin)

      assert [%{slug: "tenant/from_acme_gateway"}] = MigrationGuides.search("Acme", tenant.id)

      assert [%{slug: "from_another_api_gateway"} | _] =
               MigrationGuides.search("our gateway's consumers use key auth", nil)

      assert [%{slug: "from_a_request_collection"}] =
               MigrationGuides.search(
                 "a collection with environments and pre-request scripts",
                 nil
               )

      assert [%{slug: "from_a_hand_written_reverse_proxy_configuration"}] =
               MigrationGuides.search("server blocks with a location and proxy pass", nil)

      assert MigrationGuides.search("add a header", nil) == []
      assert MigrationGuides.search("", nil) == []
    end

    test "get_pipeline_guide's query names the guide after the recipes", %{
      tenant: tenant,
      admin: admin
    } do
      acme!(tenant, admin)
      {:ok, text} = PipelineGuide.guide(nil, "move our Acme routes", tenant.id)
      assert text =~ "A migration guide exists for this"
      assert text =~ "- migrate:tenant/from_acme_gateway: From Acme Gateway."

      # None found: the recipes' answer alone.
      {:ok, text} = PipelineGuide.guide(nil, "add a header", tenant.id)
      refute text =~ "migration guide"
    end
  end

  describe "topics" do
    test "migrate lists the guides; migrate:<slug> serves one; an unknown one is an error", %{
      tenant: tenant,
      admin: admin
    } do
      acme!(tenant, admin)
      {:ok, index} = PipelineGuide.guide("migrate", nil, tenant.id)
      assert index =~ "#### Migration guides"
      assert index =~ "- migrate:tenant/from_acme_gateway: From Acme Gateway."
      assert index =~ "- migrate:from_another_api_gateway: From another API gateway."

      {:ok, guide} = PipelineGuide.guide("migrate:tenant/from_acme_gateway", nil, tenant.id)
      assert guide =~ "Acme's developer portal."
      assert guide =~ "tell the user which pieces have no equivalent here"

      assert {:error, message} = PipelineGuide.guide("migrate:nothing", nil, tenant.id)
      assert message =~ "There is no migration guide \"nothing\" in this tenant"
      assert message =~ "- migrate:tenant/from_acme_gateway: From Acme Gateway."
      assert message =~ "- migrate:from_another_api_gateway: From another API gateway."

      # Without a tenant, the shipped ones.
      assert {:ok, _} = PipelineGuide.guide("migrate:from_a_request_collection")
      assert {:error, _} = PipelineGuide.guide("migrate:tenant/from_acme_gateway")
    end

    test "the guide's core names the migrate topic" do
      {:ok, core} = PipelineGuide.guide(nil)
      assert core =~ "- migrate: guides for an integration from another platform"
    end
  end

  describe "the line beside a message" do
    test "names a guide only when the message names its platform", %{
      tenant: tenant,
      admin: admin
    } do
      acme!(tenant, admin)

      assert [%{slug: "tenant/from_acme_gateway"}] =
               MigrationGuides.hint("We are moving our routes off Acme.", tenant.id)

      # "gateway" tells no platform apart; the shipped guides name none.
      assert MigrationGuides.hint("migrate our gateway config", tenant.id) == []
      assert MigrationGuides.hint("add a header to orders api", tenant.id) == []
      assert MigrationGuides.hint("from a request collection", nil) == []

      line =
        PageContext.api_message(nil, "Move our Acme routes",
          migration_guides: [{"tenant/from_acme_gateway", "Acme Gateway"}]
        )

      assert line =~
               "[A migration guide from Acme Gateway exists: read it with get_pipeline_guide " <>
                 "topic migrate:tenant/from_acme_gateway.]"

      assert PageContext.api_message(nil, "hello", migration_guides: []) == "hello"
    end
  end
end
