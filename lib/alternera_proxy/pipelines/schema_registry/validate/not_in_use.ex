defmodule AlterneraProxy.Pipelines.SchemaRegistry.Validate.NotInUse do
  @moduledoc """
  Refuses deleting a registry schema that a stored step, another stored
  schema or an API definition refers to (`SchemaRegistry.UsedBy`), naming the first few.
  A delete with its API definition (context `with_definition: true`,
  `ApiDefinitions.delete_held_schemas/2`) was checked there, against uses
  outside the definition, and passes.
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.Pipelines.SchemaRegistry.UsedBy

  @shown 5

  @impl true
  def validate(%{context: %{with_definition: true}}, _opts, _context), do: :ok

  def validate(changeset, _opts, _context) do
    %{tenant_id: tenant_id, name: name} = changeset.data

    case UsedBy.of(tenant_id, name) do
      {:ok, []} ->
        :ok

      {:ok, uses} ->
        {:error, field: :name, message: "#{name} is in use by #{text(uses)}"}

      {:error, _error} ->
        # Logged by `UsedBy`.
        {:error, field: :name, message: "its uses could not be read; try again"}
    end
  end

  @doc false
  def text(uses) do
    shown =
      uses
      |> Enum.take(@shown)
      |> Enum.map_join(", ", fn
        %{kind: :step, pipeline_name: pipeline, step: step} ->
          "#{pipeline} (step #{step})"

        %{kind: :parameter, pipeline_name: pipeline, parameter: name} ->
          "#{pipeline} (parameter #{name})"

        %{kind: :schema, name: name} ->
          "schema #{name}"

        %{kind: :definition, definition_name: name} ->
          "API definition #{name}"

        %{kind: :test, test_name: name} ->
          "test #{name}"

        %{kind: :pipeline_test, test_name: name, pipeline_name: pipeline} ->
          "pipeline test #{name}" <> if(pipeline, do: " of #{pipeline}", else: "")
      end)

    case length(uses) - @shown do
      more when more > 0 -> "#{shown} and #{more} more"
      _none -> shown
    end
  end
end
