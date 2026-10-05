defmodule ReactiveProxy.RoutingRules.Changes.ValidateTransformations do
  @moduledoc """
  Validates the format of routing rule transformations.

  Ensures each transformation in both request_transformations and response_transformations
  arrays is a valid Transformation struct with all required fields properly formatted.

  It also checks the two things a transformation writes into a message head
  as they stand: header names, which must be field names (RFC 9110 §5.1
  tokens), and a rewritten path, which may carry neither a space nor a
  control character. Either would change where a line of the head ends or
  what it means to the upstream that reads it. `H1PoolForwarder` applies the
  same two checks when it rebuilds a request, for rules stored before these
  existed.
  """
  use Ash.Resource.Change

  alias ReactiveProxy.Proxy.Streaming.H1Grammar
  alias ReactiveProxy.RoutingRules.Transformation

  # Validates only what this changeset WRITES — see the same note in
  # `ValidateConditions`. A rule still holding a transformation retired before
  # it was audited must stay editable, or it can never be disabled either.
  def change(changeset, _opts, _context) do
    request_transformations = written(changeset, :request_transformations)
    response_transformations = written(changeset, :response_transformations)

    with :ok <- validate_transformations_format(request_transformations, "request"),
         :ok <- validate_transformations_format(response_transformations, "response") do
      changeset
    else
      {:error, message} ->
        if String.contains?(message, "request") do
          Ash.Changeset.add_error(changeset, field: :request_transformations, message: message)
        else
          Ash.Changeset.add_error(changeset, field: :response_transformations, message: message)
        end
    end
  end

  defp written(changeset, field) do
    case Ash.Changeset.fetch_change(changeset, field) do
      {:ok, value} -> value
      :error -> []
    end
  end

  defp validate_transformations_format(nil, _type), do: :ok

  defp validate_transformations_format(transformations, type) when is_list(transformations) do
    Enum.reduce_while(transformations, :ok, fn transformation, _acc ->
      if is_map(transformation) do
        case Transformation.changeset(%Transformation{}, transformation) do
          %{valid?: true} ->
            case head_problem(transformation) do
              nil -> {:cont, :ok}
              problem -> {:halt, {:error, "Invalid #{type} transformation: #{problem}"}}
            end

          changeset ->
            {:halt,
             {:error, "Invalid #{type} transformation: #{format_changeset_errors(changeset)}"}}
        end
      else
        {:halt,
         {:error,
          "Invalid #{type} transformation: expected an object, got #{inspect(transformation)}"}}
      end
    end)
  end

  defp validate_transformations_format(_, type),
    do: {:error, "#{type}_transformations must be a list"}

  # Transformations arrive with string keys from the editor and the API and
  # with atom keys from code; the transformer reads both.
  defp head_problem(transformation) do
    case value(transformation, "type", :type) do
      "headers" -> header_name_problem(transformation)
      "path" -> path_problem(value(transformation, "value", :value))
      "rewrite" -> path_problem(value(transformation, "new_path", :new_path))
      "prefix" -> path_problem(value(transformation, "add", :add))
      _other -> nil
    end
  end

  defp header_name_problem(transformation) do
    named =
      for {key, atom_key} <- [{"add", :add}, {"set", :set}, {"modify", :modify}],
          headers = value(transformation, key, atom_key),
          is_map(headers),
          name <- Map.keys(headers),
          do: name

    removed =
      case value(transformation, "remove", :remove) do
        names when is_list(names) -> names
        _other -> []
      end

    case Enum.find(named ++ removed, &(not header_name?(&1))) do
      nil -> nil
      name -> "#{inspect(name)} is not a valid header name"
    end
  end

  defp header_name?(name) when is_binary(name), do: H1Grammar.token?(name)
  defp header_name?(name) when is_atom(name), do: H1Grammar.token?(Atom.to_string(name))
  defp header_name?(_name), do: false

  defp path_problem(path) when is_binary(path) do
    if String.match?(path, ~r/[\x00-\x20\x7F]/) do
      "path #{inspect(path)} carries a space or a control character"
    end
  end

  defp path_problem(_path), do: nil

  defp value(transformation, key, atom_key) do
    Map.get(transformation, key) || Map.get(transformation, atom_key)
  end

  defp format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} -> "#{field} #{message}" end)
  end
end
