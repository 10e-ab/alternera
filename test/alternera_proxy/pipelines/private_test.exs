defmodule AlterneraProxy.Pipelines.PrivateTest do
  @moduledoc """
  Private pipelines (`Pipelines.Private`): a pipeline whose host is
  `[private]` is accepted on write, matches no request, neither wraps nor
  is wrapped, and runs only when another pipeline's Call step calls it.
  The data migration makes the `.callee.invalid` stand-ins private.
  """
  # async: false — the migration's UPDATE reads every row of `pipelines`.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Private

  Code.require_file("priv/repo/migrations/20261029180000_private_callee_pipelines.exs")
  @migration AlterneraProxy.Repo.Migrations.PrivateCalleePipelines

  @header %{
    "id" => "mark",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Private" => "ran"}}]}
  }
  @continue %{"id" => "continue", "plugin" => "continue"}

  setup do
    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  defp create(tenant_id, host, before, name \\ nil) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      name: name || "private #{System.unique_integer([:positive])}",
      host_pattern: host,
      before: before,
      implementation: [@continue]
    })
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

  describe "private?/1" do
    test "is true for [private], on a pipeline or a pattern, around whitespace" do
      assert Private.private?("[private]")
      assert Private.private?(" [private] ")
      assert Private.private?(%{host_pattern: "[private]"})
      refute Private.private?("private")
      refute Private.private?("[::1]")
      refute Private.private?(nil)
      refute Private.private?(%{host_pattern: "api.example.com"})
    end
  end

  describe "matching" do
    test "[private] parses as private, without a warning, and matches no host" do
      log =
        capture_log(fn ->
          assert Matcher.parse_host_pattern("[private]") == {:error, :private}
          refute Matcher.host_matches?(%{host_pattern: "[private]"}, request("[private]"))
          refute Matcher.host_pattern_matches?("[private]", "api.example.com")
          assert Matcher.compile_pattern("[private]") == nil
        end)

      refute log =~ "not usable"
    end

    test "a private pipeline neither wraps nor is wrapped" do
      any = %{host_pattern: "*", conditions: [], implementation: [@continue]}
      private = %{host_pattern: "[private]", conditions: []}
      exact = %{host_pattern: "api.example.com", conditions: []}

      assert Nesting.classify(any, private) == :never
      assert Nesting.classify(private, exact) == :never
      assert Nesting.classify(any, exact) == :matches
    end
  end

  describe "writes" do
    test "[private] is accepted as a host", %{tenant_id: tenant_id} do
      assert {:ok, pipeline} = create(tenant_id, "[private]", [@header])
      assert pipeline.host_pattern == "[private]"
    end

    test "[private] is stored in one spelling", %{tenant_id: tenant_id} do
      assert {:ok, created} = create(tenant_id, " [private] ", [@header])
      assert created.host_pattern == "[private]"

      {:ok, other} = create(tenant_id, "api.example.com", [@header])

      assert {:ok, updated} =
               other
               |> Ash.Changeset.for_update(:update, %{host_pattern: "[private]  "})
               |> Ash.update(authorize?: false, tenant: tenant_id)

      assert updated.host_pattern == "[private]"
    end

    test "another bracketed host is still refused, naming [private]", %{tenant_id: tenant_id} do
      {result, _log} = with_log(fn -> create(tenant_id, "[shared]", [@header]) end)

      assert {:error, %Ash.Error.Invalid{errors: errors}} = result
      assert Enum.any?(errors, &(Exception.message(&1) =~ "[private] for a pipeline"))
    end
  end

  describe "the engine" do
    test "runs a private pipeline only when a Call step calls it", %{tenant_id: tenant_id} do
      {:ok, callee} = create(tenant_id, "[private]", [@header])

      call = %{
        "id" => "call-it",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => callee.id, "inputs" => [], "targets" => []}
      }

      {:ok, caller} = create(tenant_id, "caller.example.com", [call])

      {:ok, transformed, [applied]} =
        Pipelines.Engine.apply_pipelines(request("caller.example.com"), tenant_id)

      assert to_string(applied.id) == to_string(caller.id)
      assert transformed.headers["X-Private"] == "ran"

      assert {:ok, untouched, []} =
               Pipelines.Engine.apply_pipelines(request("[private]"), tenant_id)

      refute Map.has_key?(untouched.headers, "X-Private")
    end
  end

  describe "the migration" do
    test "makes the .callee.invalid stand-ins private and leaves other hosts",
         %{tenant_id: tenant_id} do
      {:ok, stand_in} = create(tenant_id, "erp-sapi.callee.invalid", [@header])
      {:ok, suffix} = create(tenant_id, "*.callee.invalid", [@header])
      {:ok, other_invalid} = create(tenant_id, "wbprobe.example.invalid", [@header])
      {:ok, real} = create(tenant_id, "api.example.com", [@header])

      {count, _log} = with_log(fn -> @migration.make_private(Repo) end)
      assert count >= 2

      reload = &Ash.get!(Pipeline, &1.id, authorize?: false, tenant: tenant_id)
      host = &reload.(&1).host_pattern

      assert host.(stand_in) == "[private]"
      # An editor draft started from the old host is behind it now.
      assert DateTime.compare(reload.(stand_in).updated_at, stand_in.updated_at) == :gt

      assert host.(suffix) == "[private]"
      assert host.(other_invalid) == "wbprobe.example.invalid"
      assert host.(real) == "api.example.com"
      assert reload.(real).updated_at == real.updated_at
    end
  end
end
