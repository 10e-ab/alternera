defmodule ReactiveProxy.RoutingRules.BodyTransform do
  @moduledoc """
  Body transformations of routing rules: a rule's `request_transformations`
  or `response_transformations` entries of type `body`.

      %{"type" => "body", "action" => "replace", "value" => "new body"}
      %{"type" => "body", "action" => "append", "value" => "suffix"}
      %{"type" => "body", "action" => "prepend", "value" => "prefix"}
      %{"type" => "body", "action" => "regex_replace", "pattern" => "a+", "replacement" => "b"}
      %{"type" => "body", "action" => "json_set", "field" => "user.name", "value" => ~s("Ada")}
      %{"type" => "body", "action" => "json_remove", "field" => "user.password"}
      %{"type" => "body", "action" => "json_merge", "value" => ~s({"debug": true})}

  The functions here are pure: they take the DECODED body (the codec has
  already removed chunked framing and content coding, and re-applies the
  coding afterwards) and return the new one. Which bodies are transformed at
  all, and what is done with one that cannot be, is the codecs' business;
  see the tenant setting `body_transformations_enabled`.

  ## JSON

  `field` is a dot-separated path of object keys (`user.address.city`); a
  leading `$.` is accepted and ignored. A segment that names an array
  element by index (`items.0.price`) addresses that element. `json_set`
  creates missing (or null) objects along the path, and skips when a string,
  number or boolean is in the way; its `value` is read as JSON
  (`"42"` is a number, `"\\"42\\""` a string, `"{\\"a\\": 1}"` an object), and
  a value that is not valid JSON is set as a string. `json_merge` merges a
  JSON object into the body's top-level object, recursively for nested
  objects. Key order is kept: keys that exist keep their place, new keys go
  last. The body is decoded and encoded again as a whole, so the rest of it
  keeps its meaning but not necessarily its bytes: whitespace goes, numbers
  are written the way Jason writes them (`1e3` becomes `1.0e3`, `1.50`
  becomes `1.5`) and escaped characters are written as UTF-8 (`\\u00e9`
  becomes `é`). A key that appears twice in one object is kept twice;
  `json_set` changes its first occurrence and `json_remove` removes both.

  A JSON transformation of a body that is not a JSON object, a `json_set`
  through an array index that does not exist, a `regex_replace` whose
  pattern does not compile, or one that exceeds `RegexCache`'s backtracking
  limit is skipped, and reported (`apply/2`).
  """

  alias Jason.OrderedObject
  alias ReactiveProxy.RegexCache

  @actions ~w(replace append prepend regex_replace json_set json_remove json_merge)

  @type skip :: %{action: String.t(), reason: String.t()}

  @doc "The actions a body transformation can take."
  @spec actions() :: [String.t()]
  def actions, do: @actions

  @doc "Whether a stored transformation is a body transformation."
  @spec body_transformation?(term()) :: boolean()
  def body_transformation?(%{"type" => "body"}), do: true
  def body_transformation?(%{type: "body"}), do: true
  def body_transformation?(_transformation), do: false

  @doc """
  The body transformations the given rules apply on one side, in rule order
  and, within a rule, in the order they are stored.

  Rules are the maps `RoutingRuleEngine` returns in its fired list (atom
  keys), which hold transformations as a list, or — written before lists —
  as a map keyed by type.
  """
  @spec for_rules([map()], :request | :response) :: [map()]
  def for_rules(rules, side) when is_list(rules) do
    key = if side == :request, do: :request_transformations, else: :response_transformations
    Enum.flat_map(rules, fn rule -> rule |> Map.get(key) |> body_transformations() end)
  end

  defp body_transformations(list) when is_list(list),
    do: Enum.filter(list, &body_transformation?/1)

  defp body_transformations(%{} = map) do
    case Map.get(map, "body") || Map.get(map, :body) do
      %{} = body -> [Map.put_new(stringify(body), "type", "body")]
      _ -> []
    end
  end

  defp body_transformations(_none), do: []

  @doc """
  Applies body transformations in order. Returns the new body and the
  transformations that were skipped, with why.
  """
  @spec apply(binary(), [map()]) :: {binary(), [skip()]}
  def apply(body, transformations) when is_binary(body) and is_list(transformations) do
    {body, skipped} =
      Enum.reduce(transformations, {body, []}, fn transformation, {body, skipped} ->
        transformation = stringify(transformation)
        action = Map.get(transformation, "action")

        case apply_one(action, body, transformation) do
          {:ok, new_body} ->
            {new_body, skipped}

          {:skip, reason} ->
            {body, [%{action: to_string(action), reason: reason} | skipped]}
        end
      end)

    {body, Enum.reverse(skipped)}
  end

  @doc """
  Checks a body transformation as a rule is saved. Returns `:ok` or
  `{:error, message}`.
  """
  @spec validate(map()) :: :ok | {:error, String.t()}
  def validate(transformation) do
    transformation = stringify(transformation)
    validate_action(Map.get(transformation, "action"), transformation)
  end

  defp validate_action(action, _t) when action in ["replace", "append", "prepend"], do: :ok

  defp validate_action("regex_replace", t) do
    case Map.get(t, "pattern") do
      pattern when pattern in [nil, ""] ->
        {:error, "regex_replace needs a pattern"}

      pattern ->
        case RegexCache.compile(to_string(pattern)) do
          {:ok, _regex} ->
            :ok

          {:error, reason} ->
            {:error, "regex_replace pattern does not compile: #{inspect(reason)}"}
        end
    end
  end

  defp validate_action(action, t) when action in ["json_set", "json_remove"] do
    if path_segments(Map.get(t, "field")) == [],
      do: {:error, "#{action} needs a field"},
      else: :ok
  end

  defp validate_action("json_merge", t) do
    case decode_ordered(to_string(Map.get(t, "value") || "")) do
      {:ok, %OrderedObject{}} -> :ok
      _ -> {:error, "json_merge value must be a JSON object"}
    end
  end

  defp validate_action(action, _t),
    do:
      {:error,
       "unknown body action #{inspect(action)}; expected one of #{Enum.join(@actions, ", ")}"}

  ## Text

  defp apply_one("replace", _body, t), do: {:ok, value(t)}
  defp apply_one("append", body, t), do: {:ok, body <> value(t)}
  defp apply_one("prepend", body, t), do: {:ok, value(t) <> body}

  # Through `RegexCache.safe_replace/3`: the pattern is tenant-authored and
  # runs on whole bodies, so it gets the same backtracking limit as every
  # other user pattern.
  defp apply_one("regex_replace", body, t) do
    pattern = to_string(Map.get(t, "pattern") || "")
    replacement = to_string(Map.get(t, "replacement") || "")

    case RegexCache.safe_replace(pattern, body, replacement) do
      {:ok, new_body} ->
        {:ok, new_body}

      {:error, reason} when reason in [:match_limit, :match_limit_recursion] ->
        {:skip, "pattern exceeded the backtracking limit"}

      {:error, _reason} ->
        {:skip, "pattern does not compile"}
    end
  end

  ## JSON

  defp apply_one("json_set", body, t) do
    with_json_object(body, fn json ->
      set_path(json, path_segments(Map.get(t, "field")), json_value(Map.get(t, "value")))
    end)
  end

  defp apply_one("json_remove", body, t) do
    with_json_object(body, fn json ->
      {:ok, remove_path(json, path_segments(Map.get(t, "field")))}
    end)
  end

  defp apply_one("json_merge", body, t) do
    case decode_ordered(to_string(Map.get(t, "value") || "")) do
      {:ok, %OrderedObject{} = patch} -> with_json_object(body, &{:ok, deep_merge(&1, patch)})
      _ -> {:skip, "merge value is not a JSON object"}
    end
  end

  defp apply_one(action, _body, _t), do: {:skip, "unknown action #{inspect(action)}"}

  defp with_json_object(body, fun) do
    case decode_ordered(body) do
      {:ok, %OrderedObject{} = json} ->
        # Every value here came from `Jason.decode`, so encoding cannot fail
        # today; it runs on the request path, so a failure is a skip rather
        # than an exception all the same.
        with {:ok, json} <- fun.(json), do: encode_json(json)

      {:ok, _other} ->
        {:skip, "body is not a JSON object"}

      {:error, _reason} ->
        {:skip, "body is not JSON"}
    end
  end

  defp decode_ordered(text), do: Jason.decode(text, objects: :ordered_objects)

  defp encode_json(json) do
    case Jason.encode(json) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, error} -> {:skip, "result is not encodable as JSON (#{Exception.message(error)})"}
    end
  end

  defp json_value(value) when is_binary(value) do
    case decode_ordered(value) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> value
    end
  end

  defp json_value(nil), do: nil
  defp json_value(value), do: value

  defp path_segments(field) when is_binary(field) do
    field
    |> String.trim()
    |> String.replace_prefix("$.", "")
    |> String.split(".", trim: true)
  end

  defp path_segments(_field), do: []

  defp set_path(_json, [], _value), do: {:skip, "no field"}

  defp set_path(%OrderedObject{} = object, [key], value), do: {:ok, put_key(object, key, value)}

  defp set_path(%OrderedObject{} = object, [key | rest], value) do
    # A missing or null key gets an object to set into. A key holding any
    # other value is walked into as it is, so a string or a number in the
    # way skips the action (the scalar clause below) instead of being
    # replaced, the same as an array index that does not exist.
    child =
      case get_key(object, key) do
        {:ok, nil} -> %OrderedObject{values: []}
        {:ok, nested} -> nested
        :error -> %OrderedObject{values: []}
      end

    with {:ok, child} <- set_path(child, rest, value), do: {:ok, put_key(object, key, child)}
  end

  defp set_path(list, [segment | rest], value) when is_list(list) do
    case index(segment, list) do
      {:ok, i} when rest == [] ->
        {:ok, List.replace_at(list, i, value)}

      {:ok, i} ->
        with {:ok, child} <- set_path(Enum.at(list, i), rest, value),
             do: {:ok, List.replace_at(list, i, child)}

      :error ->
        {:skip, "no array element #{segment}"}
    end
  end

  defp set_path(_scalar, [segment | _rest], _value),
    do: {:skip, "#{segment} is not inside an object or array"}

  defp remove_path(%OrderedObject{values: values} = object, [key]),
    do: %{object | values: Enum.reject(values, fn {k, _v} -> k == key end)}

  defp remove_path(%OrderedObject{} = object, [key | rest]) do
    case get_key(object, key) do
      {:ok, child} -> put_key(object, key, remove_path(child, rest))
      :error -> object
    end
  end

  defp remove_path(list, [segment | rest]) when is_list(list) do
    case {index(segment, list), rest} do
      {{:ok, i}, []} -> List.delete_at(list, i)
      {{:ok, i}, rest} -> List.update_at(list, i, &remove_path(&1, rest))
      {:error, _rest} -> list
    end
  end

  defp remove_path(other, _path), do: other

  defp deep_merge(%OrderedObject{} = left, %OrderedObject{values: patch}) do
    Enum.reduce(patch, left, fn {key, value}, acc ->
      case {get_key(acc, key), value} do
        {{:ok, %OrderedObject{} = existing}, %OrderedObject{}} ->
          put_key(acc, key, deep_merge(existing, value))

        _ ->
          put_key(acc, key, value)
      end
    end)
  end

  defp get_key(%OrderedObject{values: values}, key) do
    case List.keyfind(values, key, 0) do
      {^key, value} -> {:ok, value}
      nil -> :error
    end
  end

  # Replaces the key where it stands, or appends it.
  defp put_key(%OrderedObject{values: values} = object, key, value) do
    if List.keymember?(values, key, 0),
      do: %{object | values: List.keyreplace(values, key, 0, {key, value})},
      else: %{object | values: values ++ [{key, value}]}
  end

  defp index(segment, list) do
    case Integer.parse(segment) do
      {i, ""} when i >= 0 and i < length(list) -> {:ok, i}
      _ -> :error
    end
  end

  defp value(t), do: to_string(Map.get(t, "value") || "")

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
