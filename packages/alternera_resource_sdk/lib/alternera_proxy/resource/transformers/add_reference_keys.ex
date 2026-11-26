defmodule AlterneraProxy.Resource.Transformers.AddReferenceKeys do
  @moduledoc """
  Names the records a resource refers to by their lookup key outside the
  proxy, never by their internal id.

  For each `belongs_to` whose destination has a `lookup_key` (the resource
  itself included), with `<field>` = `<relationship>_<key>`
  (`base_currency_code` for `belongs_to :base_currency` to currencies keyed
  by `code`):

  * a public calculation `<field>`, the destination's key
    (`Calculations.ReferenceKey`), which the API, MCP and pipelines show in
    place of the id;
  * on every create and update action that accepts the reference's
    attribute, a public argument `<field>` of the key's type and
    `Changes.SetReferenceByKey`, which sets the attribute from it.

  The list is persisted as `:alternera_reference_keys` and read with
  `AlterneraProxy.Resource.Info.reference_keys/1`; `AddJsonApi` hides the
  attribute and the relationship from the JSON:API document. The
  destination's key is read at compile time, so the destination compiles
  first: two resources that refer to each other both ways cannot both be
  keyed this way.
  """

  use Spark.Dsl.Transformer

  alias AlterneraProxy.Resource.Info
  alias Ash.Resource.Info, as: ResourceInfo
  alias Spark.Dsl.Transformer

  @persisted :alternera_reference_keys

  @doc false
  def persisted_key, do: @persisted

  @impl true
  def after?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def after?(_), do: false

  @impl true
  def before?(AlterneraProxy.Resource.Transformers.AddJsonApi), do: true
  def before?(Ash.Resource.Transformers.ValidationsAndChangesForType), do: true
  def before?(_), do: false

  @impl true
  def transform(dsl) do
    self = Transformer.get_persisted(dsl, :module)

    references =
      for rel <- ResourceInfo.relationships(dsl),
          rel.type == :belongs_to,
          reference = reference(dsl, self, rel),
          reference != nil,
          do: reference

    dsl =
      Enum.reduce(references, dsl, fn reference, dsl ->
        dsl |> add_calculation(reference) |> add_arguments(reference)
      end)

    {:ok, Transformer.persist(dsl, @persisted, references)}
  end

  defp reference(dsl, self, rel) do
    with {key, key_attribute} <- destination_key(dsl, self, rel.destination),
         false <- is_nil(key_attribute) do
      %{
        relationship: rel.name,
        attribute: rel.source_attribute,
        destination: rel.destination,
        key: key,
        field: :"#{rel.name}_#{key}",
        type: key_attribute.type,
        constraints: key_attribute.constraints
      }
    else
      _ -> nil
    end
  end

  defp destination_key(dsl, self, self) do
    case Info.lookup_key(dsl) do
      nil -> nil
      key -> {key, ResourceInfo.attribute(dsl, key)}
    end
  end

  defp destination_key(_dsl, _self, destination) do
    with {:module, _} <- Code.ensure_compiled(destination),
         true <- Info.resource?(destination),
         key when not is_nil(key) <- Info.lookup_key(destination) do
      {key, ResourceInfo.attribute(destination, key)}
    else
      _ -> nil
    end
  end

  defp add_calculation(dsl, reference) do
    calculation =
      Transformer.build_entity!(Ash.Resource.Dsl, [:calculations], :calculate,
        name: reference.field,
        type: reference.type,
        constraints: reference.constraints,
        calculation:
          {AlterneraProxy.Resource.Calculations.ReferenceKey,
           relationship: reference.relationship, key: reference.key},
        public?: true,
        description: "The #{reference.key} of the record #{reference.relationship} names."
      )

    Transformer.add_entity(dsl, [:calculations], calculation, type: :append)
  end

  defp add_arguments(dsl, reference) do
    dsl
    |> Transformer.get_entities([:actions])
    |> Enum.filter(&(&1.type in [:create, :update] and reference.attribute in (&1.accept || [])))
    |> Enum.reduce(dsl, fn action, dsl ->
      argument =
        Transformer.build_entity!(Ash.Resource.Dsl, [:actions, action.type], :argument,
          name: reference.field,
          type: reference.type,
          constraints: reference.constraints,
          allow_nil?: true,
          public?: true,
          description: "The #{reference.key} of the record #{reference.relationship} names."
        )

      change =
        Transformer.build_entity!(Ash.Resource.Dsl, [:actions, action.type], :change,
          change:
            {AlterneraProxy.Resource.Changes.SetReferenceByKey,
             argument: reference.field,
             attribute: reference.attribute,
             destination: reference.destination,
             key: reference.key}
        )

      action = %{
        action
        | arguments: action.arguments ++ [argument],
          changes: [change | action.changes]
      }

      Transformer.replace_entity(dsl, [:actions], action, &(&1.name == action.name))
    end)
  end
end
