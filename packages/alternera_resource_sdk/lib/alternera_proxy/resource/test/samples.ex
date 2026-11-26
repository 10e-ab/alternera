defmodule AlterneraProxy.Resource.Test.Samples do
  @moduledoc """
  Builds a valid record of any resource, for the contract kit and for tests.

  The input for the primary create action comes from the attributes' types
  and constraints: a string, a number inside its bounds, today's date, the
  first of a `one_of` and so on. A required `belongs_to` gets a record of its
  own, made first in the same tenant. A value the types cannot guess (a
  string with a `match:` pattern, a custom type) comes from `samples`, a map
  of resource module to the attributes that override the generated ones:

      Samples.create!(Finance.Currency, tenant, actor, %{Finance.Currency => %{code: "SEK"}})

  A sample may also be a function of no arguments that returns the map,
  called for each record: a resource with two required references to the
  same parent needs two parents, and a parent with a unique attribute then
  needs a new value each time.
  """

  alias AlterneraProxy.Resource.Verifiers.Expose
  alias Ash.Resource.Info, as: ResourceInfo

  @doc "The create input for `resource`, without its required parents."
  @spec input(module(), map()) :: map()
  def input(resource, samples \\ %{}) do
    action = Expose.primary_action(resource, :create)
    sample = sample(samples, resource)
    parents = parent_attributes(resource)

    generated =
      for attr <- ResourceInfo.attributes(resource),
          attr.name in action.accept,
          attr.name not in parents,
          not attr.allow_nil?,
          is_nil(attr.default),
          not Map.has_key?(sample, attr.name),
          into: %{} do
        {attr.name, value!(resource, attr)}
      end

    Map.merge(generated, sample)
  end

  @doc "Creates a record of `resource` in `tenant` as `actor`, with its required parents."
  @spec create!(module(), String.t(), term(), map(), non_neg_integer()) :: Ash.Resource.record()
  def create!(resource, tenant, actor, samples \\ %{}, depth \\ 0) do
    action = Expose.primary_action(resource, :create)

    resource
    |> Ash.Changeset.for_create(
      action.name,
      input_with_parents!(resource, tenant, actor, samples, depth),
      tenant: tenant,
      actor: actor
    )
    |> Ash.create!()
  end

  @doc """
  The create input for `resource`, after creating a record for each required
  `belongs_to` in `tenant` as `actor`.
  """
  @spec input_with_parents!(module(), String.t(), term(), map(), non_neg_integer()) :: map()
  def input_with_parents!(resource, tenant, actor, samples \\ %{}, depth \\ 0) do
    if depth > 3 do
      raise ArgumentError,
            "#{inspect(resource)}: a chain of required belongs_to deeper than 3; give samples"
    end

    parents =
      for rel <- ResourceInfo.relationships(resource),
          rel.type == :belongs_to,
          not rel.allow_nil?,
          not Map.has_key?(sample(samples, resource), rel.source_attribute),
          into: %{} do
        parent = create!(rel.destination, tenant, actor, samples, depth + 1)
        {rel.source_attribute, Map.fetch!(parent, rel.destination_attribute)}
      end

    Map.merge(input(resource, samples), parents)
  end

  @doc "The sample attributes for `resource` in `samples`: the map, or what its function returns."
  @spec sample(map(), module()) :: map()
  def sample(samples, resource) do
    case Map.get(samples, resource, %{}) do
      fun when is_function(fun, 0) -> fun.()
      map -> map
    end
  end

  defp parent_attributes(resource) do
    for rel <- ResourceInfo.relationships(resource),
        rel.type == :belongs_to,
        do: rel.source_attribute
  end

  @strings [Ash.Type.String, Ash.Type.CiString]
  @datetimes [Ash.Type.UtcDatetime, Ash.Type.UtcDatetimeUsec, Ash.Type.DateTime]

  defp value!(resource, attr) do
    case generate(attr.type, attr.constraints || []) do
      {:ok, value} -> value
      :error -> no_guess!(resource, attr)
    end
  end

  defp generate(type, constraints) when type in @strings do
    if constraints[:match] do
      :error
    else
      string = "s#{System.unique_integer([:positive])}"
      {:ok, string |> pad(constraints[:min_length]) |> trim(constraints[:max_length])}
    end
  end

  defp generate(Ash.Type.Integer, c), do: {:ok, clamp(1, c[:min], c[:max])}

  defp generate(Ash.Type.Decimal, c),
    do: {:ok, 1 |> clamp(c[:min], c[:max]) |> to_string() |> Decimal.new()}

  defp generate(Ash.Type.Float, c), do: {:ok, 1.0 |> clamp(c[:min], c[:max]) |> Kernel.*(1.0)}
  defp generate(Ash.Type.Boolean, _c), do: {:ok, true}
  defp generate(Ash.Type.Date, _c), do: {:ok, Date.utc_today()}
  defp generate(type, _c) when type in @datetimes, do: {:ok, DateTime.utc_now()}
  defp generate(Ash.Type.UUID, _c), do: {:ok, Ecto.UUID.generate()}

  defp generate(Ash.Type.Atom, c) do
    case c[:one_of] do
      [first | _] -> {:ok, first}
      _ -> :error
    end
  end

  defp generate(_type, _c), do: :error

  defp no_guess!(resource, attr) do
    raise ArgumentError,
          "#{inspect(resource)}: cannot guess a valid #{inspect(attr.name)} " <>
            "(#{inspect(attr.type)}, #{inspect(attr.constraints)}); give one in " <>
            "samples: %{#{inspect(resource)} => %{#{attr.name}: ...}}"
  end

  defp clamp(value, min, max) do
    value = if is_number(min) and value < min, do: min, else: value
    value = if is_number(max) and value > max, do: max, else: value

    if match?(%Decimal{}, min) or match?(%Decimal{}, max),
      do: decimal_clamp(value, min, max),
      else: value
  end

  defp decimal_clamp(value, min, max) do
    value = Decimal.new(to_string(value))
    value = if min && Decimal.lt?(value, min), do: min, else: value
    if max && Decimal.gt?(value, max), do: max, else: value
  end

  defp pad(string, min) when is_integer(min) and byte_size(string) < min,
    do: String.pad_trailing(string, min, "x")

  defp pad(string, _min), do: string

  defp trim(string, max) when is_integer(max), do: String.slice(string, -max, max)
  defp trim(string, _max), do: string
end
