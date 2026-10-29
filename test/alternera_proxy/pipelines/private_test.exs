defmodule AlterneraProxy.Pipelines.PrivateTest do
  @moduledoc """
  Private pipelines (`Pipelines.Private`): a pipeline with `private: true`
  keeps its host but matches no request, interpreted or compiled, neither
  wraps nor is wrapped, and runs only when another pipeline's Call step
  calls it. The migrations turn the `.callee.invalid` stand-ins and the
  `[private]` host into the switch; the importer does the same to an old
  document, and an export carries the switch.
  """
  # async: false — the migrations' UPDATEs read every row of `pipelines`.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Private

  Code.require_file("priv/repo/migrations/20261029180000_private_callee_pipelines.exs")
  Code.require_file("priv/repo/migrations/20261029185150_private_pipeline_switch.exs")
  @stand_ins AlterneraProxy.Repo.Migrations.PrivateCalleePipelines
  @switch AlterneraProxy.Repo.Migrations.PrivatePipelineSwitch

  @header %{
    "id" => "mark",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Private" => "ran"}}]}
  }
  @continue %{"id" => "continue", "plugin" => "continue"}

  setup do
    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  defp create(tenant_id, host, before, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant_id,
          name: "private #{System.unique_integer([:positive])}",
          host_pattern: host,
          before: before,
          implementation: [@continue]
        },
        attrs
      )
    )
    |> Ash.create(authorize?: false, tenant: tenant_id)
  end

  defp request(host) do
    %{
      host: host,
      method: "GET",
      path: "/",
      url: "https://#{host}/",
      headers: %{"host" => host},
      query_string: "",
      scheme: "https",
      port: 443,
      request_id: "private-#{System.unique_integer([:positive])}"
    }
  end

  defp reload(pipeline),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: pipeline.tenant_id)

  describe "private?/1" do
    test "reads the switch, on a struct or a stored map" do
      assert Private.private?(%{private: true})
      assert Private.private?(%{"private" => true})
      refute Private.private?(%{private: false, host_pattern: "[private]"})
      refute Private.private?(%{host_pattern: "api.example.com"})
      refute Private.private?(nil)
    end
  end

  describe "matching" do
    test "a private pipeline matches no request, on its own host either" do
      private = %{private: true, host_pattern: "api.example.com", conditions: []}

      refute Matcher.matches?(private, request("api.example.com"))
      assert Matcher.matches?(%{private | private: false}, request("api.example.com"))
    end

    test "a private pipeline neither wraps nor is wrapped" do
      any = %{host_pattern: "*", conditions: [], implementation: [@continue]}
      private = %{host_pattern: "*", private: true, conditions: [], implementation: [@continue]}
      exact = %{host_pattern: "api.example.com", conditions: []}

      assert Nesting.classify(any, %{exact | host_pattern: "api.example.com"}) == :matches
      assert Nesting.classify(any, Map.put(exact, :private, true)) == :never
      assert Nesting.classify(private, exact) == :never
    end
  end

  describe "writes" do
    test "the switch is stored, off by default", %{tenant_id: tenant_id} do
      assert {:ok, plain} = create(tenant_id, "api.example.com", [@header])
      refute plain.private

      assert {:ok, private} = create(tenant_id, "api.example.com", [@header], %{private: true})
      assert private.private
      assert private.host_pattern == "api.example.com"
    end

    test "[private] is refused as a host", %{tenant_id: tenant_id} do
      {result, _log} = with_log(fn -> create(tenant_id, "[private]", [@header]) end)
      assert {:error, %Ash.Error.Invalid{}} = result
    end
  end

  describe "the engine" do
    setup %{tenant_id: tenant_id} do
      host = "caller-#{System.unique_integer([:positive])}.example.com"
      # First in priority: were it matched, it would run before the caller.
      {:ok, callee} = create(tenant_id, host, [@header], %{private: true, priority: 1})

      call = %{
        "id" => "call-it",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => callee.id, "inputs" => [], "targets" => []}
      }

      {:ok, caller} = create(tenant_id, host, [call], %{priority: 50})
      {:ok, host: host, callee: callee, caller: caller}
    end

    test "runs a private pipeline on its own host only when called",
         %{tenant_id: tenant_id, host: host, caller: caller} do
      {:ok, transformed, [applied]} = Pipelines.Engine.apply_pipelines(request(host), tenant_id)

      assert to_string(applied.id) == to_string(caller.id)
      assert transformed.headers["X-Private"] == "ran"
    end

    test "a compiled tenant gives a private pipeline no clause",
         %{tenant_id: tenant_id, host: host, callee: callee, caller: caller} do
      stored =
        for pipeline <- [callee, caller] do
          %{
            "id" => pipeline.id,
            "name" => pipeline.name,
            "host_pattern" => pipeline.host_pattern,
            "priority" => pipeline.priority,
            "enabled" => true,
            "private" => pipeline.private,
            "conditions" => [],
            "before" => pipeline.before,
            "implementation" => pipeline.implementation,
            "after" => []
          }
        end

      {:ok, _result} = Pipelines.Compiler.compile_pipelines(tenant_id, stored, version: 1)

      {:ok, tracked, applied} =
        Pipelines.Engine.apply_pipelines(request(host), tenant_id, compiled_version_override: 1)

      assert tracked.pipeline_evaluation_mode == :compiled
      assert Enum.map(applied, &to_string(&1.id)) == [to_string(caller.id)]
    end
  end

  describe "the migrations" do
    test "turn the stand-ins and [private] into the switch with any host",
         %{tenant_id: tenant_id} do
      {:ok, stand_in} = create(tenant_id, "erp-sapi.callee.invalid", [@header])
      {:ok, other_invalid} = create(tenant_id, "wbprobe.example.invalid", [@header])
      {:ok, real} = create(tenant_id, "api.example.com", [@header])

      {_count, _log} = with_log(fn -> @stand_ins.make_private(Repo) end)
      assert @switch.make_private(Repo) >= 1

      stand_in_now = reload(stand_in)
      assert stand_in_now.private
      assert stand_in_now.host_pattern == "*"
      # An editor draft started from the old host is behind it now.
      assert DateTime.compare(stand_in_now.updated_at, stand_in.updated_at) == :gt

      refute reload(other_invalid).private
      assert reload(other_invalid).host_pattern == "wbprobe.example.invalid"
      assert reload(real).updated_at == real.updated_at
    end
  end

  describe "export and import" do
    test "an export carries the switch; an old [private] host becomes it",
         %{tenant_id: tenant_id} do
      {:ok, private} =
        create(tenant_id, "api.example.com", [@header], %{private: true, name: "Shared"})

      exported = Exporter.export_pipeline(private)
      assert exported["private"] == true

      target = AlterneraProxy.TestHelpers.create_tenant().id

      older =
        exported
        |> Map.delete("private")
        |> Map.delete("id")
        |> Map.merge(%{"host_pattern" => "[private]", "name" => "Older"})

      for document <- [Map.delete(exported, "id"), older] do
        {result, _log} =
          with_log(fn ->
            Importer.apply_import(Exporter.to_yaml(document), target, :create_only)
          end)

        assert {:ok, %{pipelines: %{created: 1}}} = result
      end

      imported =
        Pipeline
        |> Ash.read!(authorize?: false, tenant: target)
        |> Map.new(&{&1.name, &1})

      assert %{private: true, host_pattern: "api.example.com"} = imported["Shared"]
      assert %{private: true, host_pattern: "*"} = imported["Older"]
    end
  end
end
