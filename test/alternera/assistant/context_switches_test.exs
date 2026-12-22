defmodule Alternera.Assistant.ContextSwitchesTest do
  @moduledoc """
  Items a tenant turns off in what the assistant gives a model
  (`Assistant.ContextSwitch`, `Assistant.ContextOverrides.disable/3` and
  `enable/3`): no row means on, a row means off, turning an item back on
  deletes the row; only known keys, never the guide's core, never by the
  assistant's own key. And each reader leaves a turned-off item out: a
  guide topic (and the core's index of topics), a recipe (lookup, search,
  the recipes topic, the shipped twin a tenant copy replaces), and the
  context report's tool list and totals.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.ContextSwitch
  alias Alternera.Mcp.ContextReport
  alias Alternera.Mcp.PipelineGuide
  alias Alternera.Mcp.RecipeCheck
  alias Alternera.Pipelines.RecipeIndex

  setup do
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  describe "the switches" do
    test "no row means on; disable writes one row, enable deletes it", %{
      tenant: tenant,
      admin: admin
    } do
      assert ContextOverrides.enabled?(tenant.id, "tool:list_pipelines")

      assert {:ok, %ContextSwitch{item: "tool:list_pipelines"}} =
               ContextOverrides.disable(tenant.id, "tool:list_pipelines", admin)

      # Twice keeps one row.
      assert {:ok, _} = ContextOverrides.disable(tenant.id, "tool:list_pipelines", admin)
      assert {:ok, [_one]} = ContextSwitch.list(actor: admin, tenant: tenant.id)

      refute ContextOverrides.enabled?(tenant.id, "tool:list_pipelines")
      assert ContextOverrides.disabled_names(tenant.id, "tool:") == MapSet.new(["list_pipelines"])

      # Another tenant has it on.
      assert ContextOverrides.enabled?(create_tenant().id, "tool:list_pipelines")

      assert :ok = ContextOverrides.enable(tenant.id, "tool:list_pipelines", admin)
      assert ContextOverrides.enabled?(tenant.id, "tool:list_pipelines")
      assert {:ok, []} = ContextSwitch.list(actor: admin, tenant: tenant.id)
      # On already: :ok.
      assert :ok = ContextOverrides.enable(tenant.id, "tool:list_pipelines", admin)

      # Deleted by another request between the read and the delete: on.
      {:ok, row} = ContextOverrides.disable(tenant.id, "conventions", admin)
      :ok = ContextSwitch.enable(row, actor: admin)

      assert :ok =
               ContextOverrides.destroy_switch(row, tenant.id, "conventions", admin)
    end

    test "only the known keys, and never the guide's core", %{tenant: tenant, admin: admin} do
      for item <- [
            "area:traffic",
            "guide:conditions",
            "guide:large-bodies",
            "conventions",
            "tool:get_pipeline_guide",
            "recipe:set_a_request_header",
            "recipe:throttle/limit_a_client",
            "recipe:tenant/our_header"
          ] do
        assert {:ok, _} = ContextOverrides.disable(tenant.id, item, admin), item
      end

      for item <- [
            "guide:core",
            "tool:assistant_permission",
            "tool:propose_form_values",
            "tool:propose_picture",
            "system_prompt",
            "area:",
            "tool:Bad Name",
            "recipe:a/b/c",
            "x"
          ] do
        assert {:error, _} = ContextOverrides.disable(tenant.id, item, admin), item
      end
    end

    test "a member below tenant admin cannot turn an item off", %{tenant: tenant} do
      member = member_with_key(tenant, :log_viewer)
      assert {:error, _} = ContextOverrides.disable(tenant.id, "conventions", member)
      assert ContextOverrides.enabled?(tenant.id, "conventions")
    end
  end

  describe "the guide" do
    test "a turned-off topic is refused and leaves the core's index", %{
      tenant: tenant,
      admin: admin
    } do
      {:ok, core} = PipelineGuide.guide(nil, nil, tenant.id)
      assert core =~ "- conditions:"
      assert {:ok, _} = PipelineGuide.guide("conditions", nil, tenant.id)

      {:ok, _} = ContextOverrides.disable(tenant.id, "guide:conditions", admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "guide:large-bodies", admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "guide:throttle", admin)

      assert {:error, message} = PipelineGuide.guide("conditions", nil, tenant.id)
      assert message =~ "turned off in this tenant"
      assert {:error, _} = PipelineGuide.guide("large_bodies", nil, tenant.id)
      assert {:error, _} = PipelineGuide.guide("throttle", nil, tenant.id)

      {:ok, core} = PipelineGuide.guide(nil, nil, tenant.id)
      refute core =~ "- conditions:"
      refute core =~ "- large-bodies:"
      refute core =~ ~r/plugin's settings and notes:.*\bthrottle\b/
      assert core =~ "- rewrites:"

      # The shipped core, what an edit is compared against, keeps them all.
      assert {:ok, shipped} = PipelineGuide.guide(nil)
      assert shipped =~ "- conditions:"
      assert ContextOverrides.status(tenant.id, "guide:core", shipped) == :shipped

      # Another tenant is served the topic.
      assert {:ok, _} = PipelineGuide.guide("conditions", nil, create_tenant().id)
    end

    test "an edited core is served as written, whatever is off", %{tenant: tenant, admin: admin} do
      {:ok, shipped} = PipelineGuide.guide(nil)
      {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "Our core.", shipped, admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "guide:conditions", admin)

      assert {:ok, "Our core."} = PipelineGuide.guide(nil, nil, tenant.id)
    end
  end

  describe "the recipes" do
    test "a turned-off recipe is not fetched, searched or listed in the topic", %{
      tenant: tenant,
      admin: admin
    } do
      slug = "send_requests_to_another_host"
      assert RecipeIndex.fetch(slug, tenant.id)
      assert PipelineGuide.recipes(tenant.id) =~ "recipe:#{slug}"

      {:ok, _} = ContextOverrides.disable(tenant.id, "recipe:" <> slug, admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "recipe:set_a_request_header", admin)

      assert RecipeIndex.disabled(tenant.id) ==
               MapSet.new([slug, "set_a_request_header"])

      refute RecipeIndex.fetch(slug, tenant.id)
      refute Enum.any?(RecipeIndex.candidates(tenant.id), &(&1.slug == slug))

      refute Enum.any?(
               RecipeIndex.search("send requests to another host", tenant_id: tenant.id),
               &(&1.slug == slug)
             )

      topic = PipelineGuide.recipes(tenant.id)
      refute topic =~ "recipe:#{slug}"
      # A full recipe leaves the topic too.
      refute topic =~ "#### Set a request header"
      assert {:error, _} = PipelineGuide.guide("recipe:" <> slug, nil, tenant.id)

      # Without a tenant, and in another, it is there.
      assert RecipeIndex.fetch(slug)
      assert RecipeIndex.fetch(slug, create_tenant().id)
    end

    test "a tenant copy turned off replaces its shipped twin no more; a copy on stays when the twin is off",
         %{tenant: tenant, admin: admin} do
      actor = member_with_key(tenant, :tenant_admin)

      {:ok, _recipe} =
        RecipeCheck.create(
          %{
            title: "Set a request header",
            description: "Our way: X-Team and X-Request-Source.",
            category: :headers,
            labels: %{"plugin" => "set"},
            pipeline_text: """
            name: orders team header
            host_pattern: api.shop.example
            before:
              - id: add-team
                plugin: set
                configuration:
                  values:
                    - {to: {in: request_headers, name: X-Team}, value: shop}
            implementation:
              - id: upstream
                type: upstream
            """,
            tests_text: """
            - name: sends X-Team shop upstream
              request: {method: GET, url: http://api.shop.example/orders/1}
              expectations:
                assertions:
                  - {type: request_header, header_name: X-Team, operator: equals, value: shop}
            """
          },
          tenant.id,
          actor
        )

      assert MapSet.member?(RecipeIndex.shadowed(tenant.id), "set_a_request_header")
      assert RecipeIndex.fetch("set_a_request_header", tenant.id).source == :tenant

      # The copy off: the shipped one is found again.
      {:ok, _} = ContextOverrides.disable(tenant.id, "recipe:tenant/set_a_request_header", admin)
      refute MapSet.member?(RecipeIndex.shadowed(tenant.id), "set_a_request_header")
      assert RecipeIndex.fetch("set_a_request_header", tenant.id).source == :shipped
      refute PipelineGuide.recipes(tenant.id) =~ "Our way"

      # The copy on, the shipped one off: the copy is found and listed.
      :ok = ContextOverrides.enable(tenant.id, "recipe:tenant/set_a_request_header", admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "recipe:set_a_request_header", admin)
      assert RecipeIndex.fetch("set_a_request_header", tenant.id).source == :tenant
      assert PipelineGuide.recipes(tenant.id) =~ "recipe:tenant/set_a_request_header"
    end
  end

  describe "the context report" do
    test "a turned-off tool leaves the tool list and the totals but stays in the Tools table", %{
      tenant: tenant,
      admin: admin
    } do
      before = ContextReport.build(tenant.id, admin)
      assert Enum.find(before.tools, &(&1.item == "tool:list_pipelines")).enabled?

      {:ok, _} = ContextOverrides.disable(tenant.id, "tool:list_pipelines", admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "area:traffic", admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "guide:conditions", admin)

      report = ContextReport.build(tenant.id, admin)

      tool = Enum.find(report.tools, &(&1.item == "tool:list_pipelines"))
      refute tool.enabled?
      refute Enum.find(report.every_request, &(&1.id == "compact_tools")).text =~ "list_pipelines"
      assert report.totals.every_request < before.totals.every_request

      refute Enum.find(report.areas, &(&1.item == "area:traffic")).enabled?
      assert Enum.find(report.areas, &(&1.item == "area:tests")).enabled?

      topic = Enum.find(report.guide, &(&1.id == "guide:conditions"))
      refute topic.enabled?
      # Measured as it reads when on.
      assert topic.bytes == Enum.find(before.guide, &(&1.id == "guide:conditions")).bytes

      # The core has no switch.
      assert hd(report.guide).item == nil

      # Nor has the tool the assistant proposes form values with
      # (assistant_permission is not in the table at all).
      assert Enum.find(report.tools, &(&1.id == "tool:propose_form_values")).item == nil
      assert Enum.find(report.tools, &(&1.id == "tool:propose_picture")).item == nil
      refute Enum.find(report.tools, &(&1.id == "tool:assistant_permission"))
      # A longer name that starts with one of them is a tool like any other.
      assert ContextSwitch.Item.valid?("tool:assistant_permission_x")
    end
  end
end
