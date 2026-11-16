defmodule AlterneraProxy.Pipelines.YamlSource.Change do
  @moduledoc """
  Keeps a resource's `source` text and the map read from it in step at a
  save (`YamlSource`). Options: `value:` the map attribute (`:body`,
  `:document`), `max_bytes:` the longest source.

    * A save that gives `source` reads it: the map is set from it, and a
      JSON source is kept as YAML. A text that does not read is refused
      under `source`, with why.
    * A save that gives only the map (an MCP call, an import, code) writes
      the source from it (`YamlSource.write/1`): the comments of the last
      text are gone, which is what giving a map means.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Pipelines.YamlSource
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def init(opts) do
    if is_atom(opts[:value]) and is_integer(opts[:max_bytes]),
      do: {:ok, opts},
      else: {:error, "value: and max_bytes: are required"}
  end

  @impl true
  def change(changeset, opts, _context) do
    value = Keyword.fetch!(opts, :value)

    cond do
      Ash.Changeset.changing_attribute?(changeset, :source) ->
        from_source(changeset, value, Keyword.fetch!(opts, :max_bytes))

      Ash.Changeset.changing_attribute?(changeset, value) ->
        case Ash.Changeset.get_attribute(changeset, value) do
          %{} = map ->
            Ash.Changeset.force_change_attribute(changeset, :source, YamlSource.write(map))

          _other ->
            changeset
        end

      true ->
        changeset
    end
  end

  defp from_source(changeset, value, max_bytes) do
    text = Ash.Changeset.get_attribute(changeset, :source) || ""

    with :ok <- size(text, max_bytes),
         {:ok, map, yaml} <- YamlSource.read(text) do
      changeset
      |> Ash.Changeset.force_change_attribute(:source, yaml)
      |> Ash.Changeset.force_change_attribute(value, map)
    else
      {:error, message} ->
        Ash.Changeset.add_error(
          changeset,
          InvalidAttribute.exception(field: :source, message: message)
        )
    end
  end

  defp size(text, max_bytes) when byte_size(text) > max_bytes,
    do: {:error, "is #{byte_size(text)} bytes, over #{max_bytes}"}

  defp size(_text, _max_bytes), do: :ok
end
