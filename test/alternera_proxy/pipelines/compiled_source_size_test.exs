defmodule AlterneraProxy.Pipelines.CompiledSourceSizeTest do
  @moduledoc """
  The generated source of a tenant's pipelines module is stored next to its
  bytecode for the "download source" button, and `CompiledModule` caps it at
  `CompiledModule.max_source_length/0`. A tenant with a few dozen pipelines
  outgrew the cap: every pipeline's prepared data was written into the source
  twice (its `do_match` clause and its `try_pipeline` clause), and the store
  failed, so the whole compile failed and the tenant stayed on its old version.
  """

  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.CompiledModule
  alias AlterneraProxy.Pipelines.Storage

  defp pipeline(attrs) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "pipeline",
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        "host_pattern" => "*.com",
        "conditions" => []
      },
      attrs
    )
  end

  # A catch-all with a body check first (a client IP condition: the host
  # itself is proven in the head), so the later pipeline is reachable only
  # through the `resume` walk and both `do_match` and `try_pipeline` are
  # generated.
  defp pipelines do
    [
      pipeline(%{
        "name" => "catchall",
        "priority" => 10,
        "conditions" => [%{"type" => "client_ip", "operator" => "starts_with", "value" => "10."}]
      }),
      pipeline(%{
        "name" => "specific",
        "priority" => 20,
        "conditions" => [%{"type" => "path", "operator" => "equals", "value" => "/x"}]
      })
    ]
  end

  test "each pipeline's prepared data is written into the source once" do
    {:ok, %{source: source}} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines(),
        version: 1,
        include_source: true
      )

    assert source =~ ~r/defp try_pipeline\(\s*1,/

    # `directives: %{}` opens every matched-pipeline payload exactly once.
    payloads = source |> String.split("directives: %{}") |> length() |> Kernel.-(1)
    assert payloads == length(pipelines())
  end

  test "a source over the cap is stored as nil instead of failing the store" do
    tenant_id = create_tenant().id
    module_name = Pipelines.Compiler.module_name_for_tenant(tenant_id, 1)
    source = String.duplicate("a", CompiledModule.max_source_length() + 1)

    assert :ok = Storage.store_bytecode(tenant_id, 1, module_name, <<1>>, source)
    assert {:ok, %{source_code: nil}} = Storage.get_module(tenant_id, 1)
  end

  test "a source within the cap is stored as it is" do
    tenant_id = create_tenant().id
    module_name = Pipelines.Compiler.module_name_for_tenant(tenant_id, 1)

    assert :ok = Storage.store_bytecode(tenant_id, 1, module_name, <<1>>, "defmodule X, do: nil")
    assert {:ok, %{source_code: "defmodule X, do: nil"}} = Storage.get_module(tenant_id, 1)
  end
end
