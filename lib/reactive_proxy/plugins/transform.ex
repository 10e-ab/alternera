defmodule ReactiveProxy.Plugins.Transform do
  @moduledoc """
  What the two transform plugins share: `Plugins.RequestTransform` changes
  the request before it is forwarded, `Plugins.ResponseTransform` the
  response before it is returned (headers, path, query, host, protocol and
  body). Each holds one side's transformations in the stored list form,

      %{"transformations" => [%{"type" => "headers", "add" => %{"X-Env" => "staging"}}]}

  validated here (`init_side/2`). The head phases are `Transform.Head`; the
  body phases are `Transform.Body` on the decoded body, asked for only when
  the list has a `"body"` transformation.

  Validation also checks the two things a transformation writes into a
  message head as they stand: header names, which must be field names
  (RFC 9110 §5.1 tokens), and a rewritten path, which may carry neither a
  space nor a control character. Either would change where a line of the
  head ends or what it means to the upstream that reads it.
  The checks run in `init/1`, so a step stored before they existed is
  refused when its pipeline is prepared and skipped as unavailable.
  `H1PoolForwarder` applies the same two checks when it rebuilds a request.
  """

  alias ReactiveProxy.Plugins.Transform.Body
  alias ReactiveProxy.Plugins.Transform.Head
  alias ReactiveProxy.Plugins.Transform.Transformation
  alias ReactiveProxy.Proxy.Streaming.H1Grammar

  @doc """
  Prepares one side's settings, `%{"transformations" => [...]}` (the key may
  be absent). `side` (`"request"` or `"response"`) names the side in the
  messages.
  """
  @spec init_side(term(), String.t()) ::
          {:ok, %{transformations: list()}} | {:error, [String.t()]}
  def init_side(settings, side) when is_map(settings) do
    unknown = settings |> Map.keys() |> Enum.map(&to_string/1) |> Kernel.--(["transformations"])

    if unknown == [] do
      list = Map.get(settings, "transformations", Map.get(settings, :transformations))

      case validate_side(list, side) do
        :ok -> {:ok, %{transformations: list || []}}
        {:error, message} -> {:error, [message]}
      end
    else
      {:error, ["Unknown #{side} transform setting(s): #{Enum.join(unknown, ", ")}"]}
    end
  end

  def init_side(_settings, side),
    do: {:error, ["#{String.capitalize(side)} transform settings must be an object"]}

  @doc "Runs the request head transformations (`Transform.Head`)."
  def run_request_head(request, transformations) do
    transformed =
      Head.apply_request_transformations(request, [%{request_transformations: transformations}])

    {:cont, transformed, %{summary: %{transformations: transformations}}}
  end

  @doc "Runs the response head transformations (`Transform.Head`)."
  def run_response_head(response, transformations) do
    transformed =
      Head.apply_response_transformations(response, [%{response_transformations: transformations}])

    {:cont, transformed, %{summary: %{transformations: transformations}}}
  end

  @doc "Whether any transformation in the list works on the body."
  def body?(transformations), do: Enum.any?(transformations, &Body.body_transformation?/1)

  @doc "Whether any transformation in the list works on the head."
  def head?(transformations), do: Enum.any?(transformations, &(not Body.body_transformation?(&1)))

  @doc "Runs the body transformations of the list on a decoded body (`Transform.Body`)."
  def run_body(body, transformations) do
    {new_body, skipped} =
      Body.apply(body, Enum.filter(transformations, &Body.body_transformation?/1))

    {:ok, new_body, %{skipped: skipped}}
  end

  @doc ~s{"N <side> transformation(s)", or "No transformations".}
  def describe_side(settings, side) when is_map(settings) do
    case length(Map.get(settings, "transformations", Map.get(settings, :transformations)) || []) do
      0 -> "No transformations"
      1 -> "1 #{side} transformation"
      n -> "#{n} #{side} transformations"
    end
  end

  def describe_side(_settings, _side), do: "No transformations"

  @doc """
  Checks one side's list of transformations. `side` (`"request"` or
  `"response"`) appears in the message.
  """
  @spec validate_side(term(), String.t()) :: :ok | {:error, String.t()}
  def validate_side(nil, _side), do: :ok

  def validate_side(transformations, side) when is_list(transformations) do
    Enum.reduce_while(transformations, :ok, fn transformation, _acc ->
      if is_map(transformation) do
        case Transformation.changeset(%Transformation{}, transformation) do
          %{valid?: true} ->
            case head_problem(transformation) do
              nil -> {:cont, :ok}
              problem -> {:halt, {:error, "Invalid #{side} transformation: #{problem}"}}
            end

          changeset ->
            {:halt,
             {:error, "Invalid #{side} transformation: #{format_changeset_errors(changeset)}"}}
        end
      else
        {:halt,
         {:error,
          "Invalid #{side} transformation: expected an object, got #{inspect(transformation)}"}}
      end
    end)
  end

  def validate_side(_other, side), do: {:error, "#{side} transformations must be a list"}

  # Transformations arrive with string keys from the editor and the API and
  # with atom keys from code; `Transform.Head` reads both.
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
