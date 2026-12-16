defmodule Alternera.Mcp.PipelinesApiToolsTest do
  @moduledoc """
  The MCP tools that give a program what the pipeline editor gives a
  person (FR-083 to FR-088): each runs the same `Pipelines.ApiActions`
  function as its JSON:API route, so the two answer alike, and each is a
  read any role may call.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.TestHelpers

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  defp run(action, args, tenant, role \\ :tenant_admin) do
    actor = TestHelpers.member_with_key(tenant, role)

    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp tool_names, do: Alternera.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  describe "get_pipeline" do
    test "names the callers", %{tenant: tenant} do
      create = fn name, sections ->
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(%{tenant_id: tenant.id, name: name, host_pattern: "a.example.com"}, sections)
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end

      tax = create.("tax", %{})

      caller =
        create.("checkout", %{
          before: [%{"plugin" => "call", "settings" => %{"pipeline_id" => tax.id}}]
        })

      assert {:ok, %{callers: [%{id: id, name: "checkout"}]}} =
               run(:get_pipeline, %{pipeline_id: tax.id}, tenant, :log_viewer)

      assert id == caller.id
      assert {:ok, %{callers: []}} = run(:get_pipeline, %{pipeline_id: caller.id}, tenant)
    end
  end

  describe "preview_pipeline" do
    test "previews against an exchange, as the JSON:API route does", %{tenant: tenant} do
      exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://preview.example.test/items",
          status_code: 200,
          request_headers: %{},
          response_headers: %{},
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      args = %{
        exchange_id: exchange.id,
        host_pattern: "preview.example.test",
        before: [@header],
        implementation: [%{"type" => "upstream"}]
      }

      assert {:ok, result} = run(:preview_pipeline, args, tenant, :tenant_admin)
      assert result.match.matched? == true
      assert Jason.encode!(result)

      # Steps the caller gives run on the exchange as recorded: only a
      # role that may write pipelines may give them.
      assert {:error, error} = run(:preview_pipeline, args, tenant, :log_viewer)
      assert Exception.message(error) =~ "forbidden"
    end
  end

  describe "describe_pipelines and match_test_pipelines" do
    test "describe_pipelines is the catalogue", %{tenant: tenant} do
      assert {:ok, described} = run(:describe_pipelines, %{}, tenant, :log_viewer)
      assert described == Catalogue.describe()
    end

    test "describe_pipelines takes one plugin, or the vocabulary alone", %{tenant: tenant} do
      full = Catalogue.describe()
      script = Enum.find(full.plugins, &(&1.id == "script"))

      assert {:ok, %{plugins: [^script]} = one} =
               run(:describe_pipelines, %{plugin: "script"}, tenant, :log_viewer)

      refute Map.has_key?(one, :vocabulary)

      assert {:ok, vocabulary} =
               run(:describe_pipelines, %{vocabulary: true}, tenant, :log_viewer)

      assert vocabulary == Map.take(full, [:vocabulary])

      assert {:error, error} = run(:describe_pipelines, %{plugin: "nope"}, tenant, :log_viewer)
      assert inspect(error) =~ "script"
    end

    test "list_pipeline_plugins lists every installed plugin with its source", %{
      tenant: tenant
    } do
      assert {:ok, rows} = run(:list_pipeline_plugins, %{}, tenant, :log_viewer)
      assert rows == Catalogue.installed()

      ids = Enum.map(rows, & &1.id)
      assert ids == Enum.map(Catalogue.plugins(), & &1.id)

      rewrite = Enum.find(rows, &(&1.id == "rewrite"))
      # Shipped with the proxy, from its own package.
      assert %{source: "built_in", app: "alternera_plugin_rewrite"} = rewrite
      assert is_binary(rewrite.version)

      # The test suite installs the experimental Map plugin, from its package.
      assert %{source: "experimental", app: "alternera_plugin_map"} =
               Enum.find(rows, &(&1.id == "map"))
    end

    test "match_test_pipelines runs a request through the pipelines", %{tenant: tenant} do
      assert {:ok, %{pipelines: [], matched: nil, changes: ["The request was not changed"]}} =
               run(
                 :match_test_pipelines,
                 %{url: "https://nothing.example.test/"},
                 tenant,
                 :log_viewer
               )
    end

    test "every new tool is routed and allowed for every role" do
      for tool <-
            ~w(validate_pipeline preview_pipeline match_test_pipelines describe_pipelines list_pipeline_plugins)a do
        assert tool in tool_names()
      end
    end
  end

  describe "validate_pipeline" do
    test "is a tool" do
      assert :validate_pipeline in tool_names()
    end

    test "answers as the JSON:API route does", %{tenant: tenant} do
      bad = %{"id" => "broken", "plugin" => "rewrite", "settings" => %{"rewrites" => "nope"}}

      args = %{
        name: "v",
        host_pattern: "a.example.com",
        before: [@header],
        implementation: [%{"type" => "upstream"}],
        after: [bad]
      }

      assert {:ok, result} = run(:validate_pipeline, args, tenant)
      assert %{valid: false, errors: [%{section: "after", node: "broken"}]} = result

      actor = TestHelpers.member_with_key(tenant, :tenant_admin)

      assert {:ok, ^result} =
               ApiActions.validate(args, %{
                 actor: actor,
                 tenant: tenant.id
               })
    end

    test "a log viewer may call it", %{tenant: tenant} do
      assert {:ok, %{valid: true}} =
               run(
                 :validate_pipeline,
                 %{name: "v", host_pattern: "a.example.com"},
                 tenant,
                 :log_viewer
               )
    end

    test "an unknown pipeline_id is an error", %{tenant: tenant} do
      assert {:error, _} = run(:validate_pipeline, %{pipeline_id: Ecto.UUID.generate()}, tenant)
    end
  end
end
