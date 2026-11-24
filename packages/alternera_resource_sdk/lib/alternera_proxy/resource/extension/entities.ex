defmodule AlterneraProxy.Resource.Extension.Entities do
  @moduledoc false
  # The DSL entities both a resource's `ui` and a domain's `alternera_ui`
  # declare, built here so either extension can name them at compile time.

  @doc "`workbench_item :id, \"Label\", Module`."
  def workbench_item do
    %Spark.Dsl.Entity{
      name: :workbench_item,
      describe: "A LiveComponent offered as a Workbench tab.",
      target: AlterneraProxy.Resource.Extension.Surface,
      args: [:id, :label, :module],
      identifier: :id,
      auto_set_fields: [kind: :workbench_item],
      schema: [
        id: [type: :atom, required: true],
        label: [type: :string, required: true],
        module: [type: :atom, required: true],
        description: [type: :string, required: true]
      ]
    }
  end

  @doc "`page :id, \"Label\", Module`."
  def page do
    %Spark.Dsl.Entity{
      name: :page,
      describe: "A LiveComponent the host serves at a page of its own.",
      target: AlterneraProxy.Resource.Extension.Surface,
      args: [:id, :label, :module],
      identifier: :id,
      auto_set_fields: [kind: :page],
      schema: [
        id: [type: :atom, required: true],
        label: [type: :string, required: true],
        module: [type: :atom, required: true],
        description: [type: :string, required: true]
      ]
    }
  end
end
