defmodule AlterneraProxy.Resource.DomainExtension do
  @moduledoc """
  Lists each resource's version resource in a package's domain, so that
  `ash.codegen` writes the versions tables and Ash finds the versions.

  AshPaperTrail's own `include_versions? true` does the same, but it reads
  each resource's extensions to do so, which makes the domain's compile wait
  for its resources while each resource's compile reads the package id from
  the domain. The version module's name is known without compiling the
  resource (`<resource>.Version`, AshPaperTrail's), so this extension adds it
  by name.
  """

  use Spark.Dsl.Extension, transformers: [__MODULE__.AddVersions]

  defmodule AddVersions do
    @moduledoc false
    use Spark.Dsl.Transformer

    alias Spark.Dsl.Transformer

    @impl true
    def transform(dsl) do
      listed = dsl |> Transformer.get_entities([:resources]) |> Enum.map(& &1.resource)

      versions =
        for resource <- listed,
            List.last(Module.split(resource)) != "Version",
            version = Module.concat(resource, Version),
            version not in listed,
            do: version

      Enum.reduce(versions, {:ok, dsl}, fn version, {:ok, dsl} ->
        entity =
          Transformer.build_entity!(Ash.Domain.Dsl, [:resources], :resource, resource: version)

        {:ok, Transformer.add_entity(dsl, [:resources], entity, type: :append)}
      end)
    end
  end
end
