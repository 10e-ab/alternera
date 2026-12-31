defmodule Alternera.SimulationsGuideExampleTest do
  @moduledoc "The pipeline that `docs/user/simulations.md` shows whole is one that can be saved."
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.PipelineText
  alias Alternera.Pipelines.Validation

  test "the example under Requests that depend on each other is valid" do
    [_all, yaml] =
      Regex.run(~r/```yaml\n(.*?)```/s, File.read!("docs/user/simulations.md"))

    assert {:ok, attrs} = PipelineText.parse(yaml)
    attrs = Map.reject(attrs, fn {_field, value} -> is_nil(value) end)
    tenant = Alternera.TestHelpers.create_tenant()
    assert %{valid: true, errors: []} = Validation.validate(attrs, tenant_id: tenant.id)
  end
end
