defmodule AlterneraProxy.Pipelines.ApiDefinitions.SchemaRefs do
  @moduledoc """
  Whether a definition's schema and a pipeline's say the same thing once
  each `registry:` reference is read as the schema it names, for the drift
  report's body and response facts (`ApiDefinitions.Drift`).

  The same schema can be written two ways. A definition refers to
  `registry:common/HealthResponse` and lists `common: ^1.0` under
  `x-alternera-dependencies` (`ApiDefinitions.Versions`); a pipeline's
  Validate JSON refers to `registry:common/HealthResponse@^1.0`. Both read
  the release of `common` that `^1.0` picks. So before two schemas are
  compared, every reference is rewritten to the one form both sides share:

    * a definition's reference without a version takes the range its
      dependencies give the namespace, and one with none stays without;
    * a range becomes the release it picks (`ns=version`, the form
      `SchemaRegistry` pins a released schema's own references with),
      among the releases `side` counts (`Versions.cutoff/2`); a range no
      release matches stays as written, so it differs from any other;
    * `draft`, and no version at all, read the stored schema: both become
      no version.

  Only `$ref` values change; data keywords (`const`, `enum`, `default`,
  `examples`) are left as written, as `SchemaRegistry.pin_references/2`
  leaves them.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.Semver

  @data_keywords ~w(const enum default examples)
  @named_keywords ~w(properties patternProperties $defs definitions dependentSchemas dependencies)

  @type comparer :: (term(), term() -> boolean())

  @doc """
  A function telling whether a definition's schema (first) and a
  pipeline's (second) are the same (see the moduledoc), for `document`'s
  dependencies on `side` (`:saved` reads every release, `:live` those the
  active pipeline release counts). The releases are read only for a pair
  of schemas that holds a range to pick (most hold none, and the drift
  report asks only about schemas written differently); when they cannot be
  read (`Versions` logs it) ranges stay as written.
  """
  @spec comparer(String.t(), map() | nil, :saved | :live) :: comparer()
  def comparer(tenant_id, document, side) do
    dependencies =
      case Versions.dependencies(document || %{}) do
        {:ok, dependencies} ->
          dependencies

        {:error, message} ->
          Logger.warning(
            "API definition of tenant #{tenant_id}: its dependencies are not read for the " <>
              "drift report's schemas (#{message}); its references compare as written"
          )

          %{}
      end

    fn definition, pipeline ->
      pick =
        if picks?(definition, dependencies) or picks?(pipeline, %{}),
          do: picker(tenant_id, side),
          else: &unpicked/2

      canonical(definition, dependencies, pick) == canonical(pipeline, %{}, pick)
    end
  end

  # Whether `schema` holds a reference whose range needs a release picked.
  defp picks?(schema, dependencies) do
    canonical(schema, dependencies, fn _namespace, _range -> throw(:picks) end)
    false
  catch
    :picks -> true
  end

  defp unpicked(_namespace, range), do: range

  @doc false
  # `schema` with each reference in the shared form; `dependencies` are
  # the definition's (none for a pipeline), `pick` a range's release.
  @spec canonical(term(), %{String.t() => String.t()}, (String.t(), String.t() -> term())) ::
          term()
  def canonical(%{"$ref" => "registry:" <> reference} = schema, dependencies, pick) do
    schema
    |> Map.delete("$ref")
    |> canonical(dependencies, pick)
    |> Map.put("$ref", Closure.ref(reference(reference, dependencies, pick)))
  end

  def canonical(schema, dependencies, pick) when is_map(schema) do
    Map.new(schema, fn
      {key, value} when key in @data_keywords ->
        {key, value}

      {key, named} when key in @named_keywords and is_map(named) ->
        {key, Map.new(named, fn {sub, value} -> {sub, canonical(value, dependencies, pick)} end)}

      {key, value} ->
        {key, canonical(value, dependencies, pick)}
    end)
  end

  def canonical(list, dependencies, pick) when is_list(list),
    do: Enum.map(list, &canonical(&1, dependencies, pick))

  def canonical(other, _dependencies, _pick), do: other

  defp reference(reference, dependencies, pick) do
    {name, version} = Closure.split_version(reference)
    namespace = ApiDefinitions.namespace_of(name)
    version = version || (namespace && Map.get(dependencies, namespace))

    cond do
      Semver.draft?(version) -> name
      String.contains?(version, "=") -> name <> "@" <> version
      namespace == nil -> name <> "@" <> version
      true -> name <> "@" <> pick.(namespace, version)
    end
  end

  # A range's release among the side's, as `ns=version`; the range itself
  # when none matches or the releases are unreadable.
  defp picker(tenant_id, side) do
    with {:ok, entries} <- Versions.index(tenant_id),
         {:ok, cutoff} <- Versions.cutoff(tenant_id, if(side == :live, do: :live, else: :newest)) do
      fn namespace, range ->
        case Versions.pick(entries, {:namespace, namespace}, range, cutoff) do
          {:ok, entry} -> "#{entry.namespace}=#{entry.version}"
          {:error, _message} -> range
        end
      end
    else
      :error -> &unpicked/2
    end
  end
end
