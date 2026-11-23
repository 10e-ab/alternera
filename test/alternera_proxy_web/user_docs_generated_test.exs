defmodule AlterneraProxyWeb.UserDocsGeneratedTest do
  @moduledoc """
  The five reference pages are generated from the code at compile time
  (`specs/039-user-guide-full/contracts/generated-reference.md`): a page
  lists exactly what the source declares, so the source and the page cannot
  drift apart.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.Builder
  alias AlterneraProxyWeb.UserDocs.Generated
  alias AlterneraProxyWeb.UserDocs.Omitted

  @slugs ~w(reference-settings reference-mcp-tools reference-json-api reference-licensing reference-plugins)

  defp page!(slug) do
    assert {:ok, page} = UserDocs.fetch(slug), "missing generated page #{slug}"
    page
  end

  defp h2_texts(page), do: for({2, _id, text, _pro} <- page.toc, do: text)
  defp h3_ids(page), do: for({3, id, _text, _pro} <- page.toc, do: id)

  defp rows(html), do: Regex.scan(~r/<tr>.*?<\/tr>/s, html) |> List.flatten()

  # The HTML from the heading with `id` to the next h2 or h3: one plugin's
  # settings, so a key two plugins share (`status`) is looked up in its own.
  defp section_html(html, id) do
    [_before, rest] = String.split(html, ~s(id="#{id}"), parts: 2)
    rest |> String.split(~r/<h[23][\s>]/, parts: 2) |> hd()
  end

  # `x` renders as <code class="inline">x</code>
  defp code(text), do: ~s(<code class="inline">#{text}</code>)
  defp cell(text), do: ~r/>\s*#{Regex.escape(text)}\s*</

  describe "every generated page" do
    test "exists in the Reference section, is marked generated and carries no verified marker" do
      for slug <- @slugs do
        page = page!(slug)
        assert page.section == "Reference", slug
        assert page.generated == true, slug
        assert page.verified == nil, slug
      end
    end

    test "is deterministic: the generator emits the same bytes twice" do
      for mod <- [
            Generated.Settings,
            Generated.McpTools,
            Generated.JsonApi,
            Generated.Licensing,
            Generated.Plugins
          ] do
        assert mod.markdown() == mod.markdown()
      end
    end
  end

  describe "reference-settings" do
    test "has one h2 per settings group, in settings_field_groups/0 order" do
      page = page!("reference-settings")
      groups = Tenant.settings_field_groups()
      assert length(groups) == 16

      assert h2_texts(page) ==
               Enum.map(groups, fn {group, _, _} -> Generated.Settings.group_title(group) end)
    end

    test "has one row per field with its type" do
      page = page!("reference-settings")

      for {_group, _action, fields} <- Tenant.settings_field_groups(), field <- fields do
        assert page.html =~ code(field), "no row for #{field}"
      end

      field_rows = Enum.filter(rows(page.html), &(&1 =~ "<code"))
      total = Tenant.settings_field_groups() |> Enum.flat_map(&elem(&1, 2)) |> length()
      assert length(field_rows) == total
    end

    test "description ratchet: no settings field is missing a description" do
      # Baseline recorded 2026-09-07: every field had one. A field added
      # without `description:` renders an empty cell — give it one instead
      # of raising this number.
      assert Generated.Settings.fields_without_description() == []
    end
  end

  describe "reference-mcp-tools" do
    # Camel is shipped, so the guide documents its plugin's tools.
    test "lists the tools of a shipped plugin" do
      html = page!("reference-mcp-tools").html
      assert html =~ ~s(<h3 id="camel_check_route">)
      assert html =~ ~s(<h3 id="camel_describe_host">)
    end

    test "lists every tool of the MCP domain, grouped by tools module" do
      page = page!("reference-mcp-tools")

      tools =
        AlterneraProxy.Mcp
        |> AshAi.Info.tools()
        |> Enum.reject(
          &(Omitted.omitted?({:mcp_tool, &1.name}) or
              Omitted.omitted?({:mcp_tools_module, &1.resource}) or
              AlterneraProxyWeb.UserDocs.Generated.McpTools.undocumented_plugin_tool?(&1))
        )

      assert length(h3_ids(page)) == length(tools)

      for tool <- tools do
        assert page.html =~ ~s(<h3 id="#{tool.name}">), "no heading for #{tool.name}"
        assert tool.description not in [nil, ""], "#{tool.name} has no description"
      end

      modules = tools |> Enum.map(& &1.resource) |> Enum.uniq()
      assert length(h2_texts(page)) == length(modules)
      assert h2_texts(page) == Enum.sort(h2_texts(page))
    end

    test "shows the arguments of a tool with their required flag" do
      page = page!("reference-mcp-tools")
      assert page.html =~ ~s(<h3 id="create_pipeline">)
      assert page.html =~ code("conditions")
    end
  end

  describe "reference-json-api" do
    test "lists every resource that carries a json_api block, under its domain" do
      page = page!("reference-json-api")

      resources =
        for domain <- AlterneraProxyWeb.AshJsonApiRouter.domains(),
            not Omitted.omitted?({:json_api_domain, domain}),
            resource <- Ash.Domain.Info.resources(domain),
            AshJsonApi.Resource in Spark.extensions(resource),
            AshJsonApi.Resource.Info.routes(resource) != [],
            not Omitted.omitted?({:json_api_resource, resource}),
            do: {domain, resource}

      assert resources != []

      for {domain, resource} <- resources do
        type = AshJsonApi.Resource.Info.type(resource)
        # The heading's id is GitHub's: a resource package's dotted type
        # (`finance.currency`) loses its dot.
        id = Builder.slugify(type)
        assert page.html =~ ~s(<h3 id="#{id}"), "#{inspect(resource)} (#{type}) missing"
        assert Generated.JsonApi.domain_title(domain) in h2_texts(page)
      end

      for {_domain, resource} <- resources, route <- AshJsonApi.Resource.Info.routes(resource) do
        assert page.html =~ Phoenix.HTML.html_escape(route.route) |> Phoenix.HTML.safe_to_string(),
               "route #{route.route} of #{inspect(resource)} missing"
      end
    end
  end

  describe "reference-licensing" do
    test "has one row per feature and marks the free-tier ones" do
      page = page!("reference-licensing")
      feature_rows = Enum.filter(rows(page.html), &(&1 =~ "<code"))

      features =
        Enum.reject(Licensing.features(), &Omitted.omitted?({:licensing_feature, &1}))

      assert length(feature_rows) == length(features)

      for feature <- features do
        row = Enum.find(feature_rows, &(&1 =~ code(feature)))
        assert row, "no row for #{feature}"

        assert row =~
                 Phoenix.HTML.html_escape(Licensing.description(feature))
                 |> Phoenix.HTML.safe_to_string()

        if feature in Licensing.free_features(),
          do: assert(row =~ cell("yes"), "#{feature} should be marked free"),
          else: assert(row =~ cell("no"), "#{feature} should not be marked free")
      end
    end

    test "lists the resources feature (spec 069)" do
      assert page!("reference-licensing").html =~ code(:resources)
    end
  end

  describe "reference-plugins" do
    test "has one section per shipped plugin, read from the registry" do
      page = page!("reference-plugins")
      plugins = StepKinds.shipped()

      # Locations, the shape every location field takes, is printed once
      # ahead of the plugins and the pipeline constructs.
      assert h2_texts(page) == ["Locations" | Enum.map(plugins, &StepKinds.meta(&1).name)]

      for plugin <- plugins do
        meta = StepKinds.meta(plugin)
        # The row whose first cell is the id and that lists its phases: a
        # settings table may name the id as a value (`continue` is a plugin
        # and an `on_invalid` value) or a field (`set` is a plugin and a
        # header rewrite's field).
        row =
          Enum.find(
            rows(page.html),
            &(&1 =~ ~r/^<tr><td[^>]*>#{Regex.escape(code(meta.id))}<\/td>/ and
                &1 =~ Enum.join(Generated.Plugins.phases(plugin), ", "))
          )

        assert row, "no row for #{meta.id}"

        assert page.html =~
                 Phoenix.HTML.html_escape(meta.description) |> Phoenix.HTML.safe_to_string()

        assert Generated.Plugins.phases(plugin) != [], "#{meta.id} implements no phase"
        assert row =~ Enum.join(Generated.Plugins.phases(plugin), ", ")
        assert row =~ Generated.Plugins.sides_label(plugin)

        if meta.feature,
          do: assert(row =~ code(meta.feature)),
          else: assert(row =~ cell("none"))
      end
    end

    test "marks a licence-gated plugin's section as gated" do
      page = page!("reference-plugins")

      for plugin <- PluginRegistry.shipped() do
        meta = plugin.__plugin__()

        assert {2, _id, _text, gated?} =
                 Enum.find(page.toc, fn {_level, _id, text, _pro} -> text == meta.name end)

        assert gated? == (meta.feature != nil), meta.id
      end
    end

    test "lists each plugin's settings, read from its settings_schema/0" do
      page = page!("reference-plugins")

      for plugin <- PluginRegistry.shipped(),
          meta = plugin.__plugin__(),
          fields = AlterneraProxyWeb.UserDocs.Generated.Plugins.documented_fields(plugin, meta),
          fields != [] do
        heading = "#{meta.name} settings"

        # Under the plugin's h2, so a gated plugin's settings are gated too.
        assert {3, heading_id, ^heading, gated?} =
                 Enum.find(page.toc, fn {_level, _id, text, _pro} -> text == heading end)

        assert gated? == (meta.feature != nil)
        settings_html = section_html(page.html, heading_id)

        for field <- fields do
          # By the key's own cell: another key's description may name it.
          row = Enum.find(rows(settings_html), &(&1 =~ ">" <> code(field.key) <> "</td>"))
          assert row, "no row for #{meta.id} #{field.key}"
          assert row =~ cell(if field.required, do: "yes", else: "no")

          for value <- Map.get(field, :values, []), do: assert(row =~ code(value))
          for {alias, _} <- Map.get(field, :aliases, %{}), do: assert(row =~ code(alias))

          with {min, max} <- Map.get(field, :range), do: assert(row =~ "#{min}–#{max}")

          with %{variants: variants} <- Map.get(field, :item) do
            for variant <- variants do
              assert page.html =~ "<strong>#{code(variant.value)}</strong>",
                     "no paragraph for #{meta.id} #{variant.value}"

              for f <- variant.fields, do: assert(page.html =~ code(f.key))
            end
          end
        end
      end
    end
  end
end
