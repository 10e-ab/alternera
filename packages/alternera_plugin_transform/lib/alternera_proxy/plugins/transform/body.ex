defmodule AlterneraProxy.Plugins.Transform.Body do
  @moduledoc """
  Body transformations of pipelines: the entries of a Transform step's
  `transformations` list (`Plugins.Transform`). Each is a body action with
  the fields it reads, and no `type`:

      %{"action" => "replace", "value" => "new body"}
      %{"action" => "append", "value" => "suffix"}
      %{"action" => "prepend", "value" => "prefix"}
      %{"action" => "regex_replace", "pattern" => "a+", "replacement" => "b"}
      %{"action" => "json_set", "field" => "user.name", "value" => ~s("Ada")}
      %{"action" => "json_remove", "field" => "user.password"}
      %{"action" => "json_rename", "field" => "user.name", "to" => "user.full_name"}
      %{"action" => "json_merge", "value" => ~s({"debug": true})}

  The functions here are pure: they take the DECODED body (the codec has
  already removed chunked framing and content coding, and re-applies the
  coding afterwards) and return the new one. Which bodies are transformed at
  all, and what is done with one that cannot be, is the codecs' business;
  see the tenant setting `body_transformations_enabled`.

  ## JSON

  `field` is a dot-separated path of object keys (`user.address.city`); a
  leading `$.` is accepted and ignored. A segment that names an array
  element by index (`items.0.price`) addresses that element
  (`Plugin.JsonPath`, shared with the Map plugin). `json_set`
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

  `json_rename` moves the value at `field` to the path `to`. Within one
  object (`user.name` to `user.full_name`) the key is renamed where it
  stands, so the object keeps its key order, and a key already named `to`
  there is replaced. To any other path the value is removed and then set
  as `json_set` sets it, creating missing objects along the way. A `field`
  that does not exist skips the action.

  A JSON transformation of a body that is not a JSON object, a `json_set`
  through an array index that does not exist, a `json_rename` of a field
  that does not exist, a `regex_replace` whose
  pattern does not compile, or one that exceeds `Transform.Regex`'s backtracking
  limit is skipped, and reported (`apply/2`).
  """

  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugins.Transform.Regex, as: SafeRegex
  alias Jason.OrderedObject

  @actions ~w(replace append prepend regex_replace json_set json_remove json_rename json_merge)

  @type skip :: %{action: String.t(), reason: String.t()}

  @doc "The actions a body transformation can take."
  @spec actions() :: [String.t()]
  def actions, do: @actions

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

  @streaming ~w(replace append prepend)

  @doc "An action's name as text, from either key form."
  @spec action_name(map()) :: String.t()
  def action_name(action), do: to_string(Map.get(action, "action") || Map.get(action, :action))

  @doc "The actions that can work on a body as it passes (`filter/1`)."
  @spec streaming_actions() :: [String.t()]
  def streaming_actions, do: @streaming

  @doc """
  `replace`, `append` and `prepend` transformations folded into one filter,
  in order: the text before the body, whether the body itself goes on,
  and the text after it. `prefix <> body <> suffix` (the body dropped
  when `keep?` is false) is what `apply/2` gives: a replace drops the body
  and what came before it, its value becomes the suffix an append adds to.
  Every transformation must be one of `streaming_actions/0`; the caller
  checks that first (`Plugins.Transform.streams?/1`), and any other action
  raises.
  """
  @spec filter([map()]) :: %{prefix: binary(), keep?: boolean(), suffix: binary()}
  def filter(transformations) when is_list(transformations) do
    Enum.reduce(transformations, %{prefix: "", keep?: true, suffix: ""}, fn transformation, acc ->
      transformation = stringify(transformation)

      case Map.get(transformation, "action") do
        "append" -> %{acc | suffix: acc.suffix <> value(transformation)}
        "prepend" -> %{acc | prefix: value(transformation) <> acc.prefix}
        "replace" -> %{prefix: "", keep?: false, suffix: value(transformation)}
      end
    end)
  end

  @doc """
  Checks a body transformation as its step is saved. Returns `:ok` or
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
        case SafeRegex.compile(to_string(pattern)) do
          {:ok, _regex} ->
            :ok

          {:error, reason} ->
            {:error, "regex_replace pattern does not compile: #{inspect(reason)}"}
        end
    end
  end

  defp validate_action(action, t) when action in ["json_set", "json_remove"] do
    if JsonPath.segments(Map.get(t, "field")) == [],
      do: {:error, "#{action} needs a field"},
      else: :ok
  end

  defp validate_action("json_rename", t) do
    cond do
      JsonPath.segments(Map.get(t, "field")) == [] -> {:error, "json_rename needs a field"}
      JsonPath.segments(Map.get(t, "to")) == [] -> {:error, "json_rename needs a new field"}
      true -> :ok
    end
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

  # Through `Transform.Regex.safe_replace/3`: the pattern is tenant-authored and
  # runs on whole bodies, so it gets the same backtracking limit as every
  # other user pattern.
  defp apply_one("regex_replace", body, t) do
    pattern = to_string(Map.get(t, "pattern") || "")
    replacement = to_string(Map.get(t, "replacement") || "")

    case SafeRegex.safe_replace(pattern, body, replacement) do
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
      case JsonPath.put(
             json,
             JsonPath.segments(Map.get(t, "field")),
             JsonPath.literal(Map.get(t, "value"))
           ) do
        {:ok, json} -> {:ok, json}
        {:error, reason} -> {:skip, reason}
      end
    end)
  end

  defp apply_one("json_remove", body, t) do
    with_json_object(body, fn json ->
      {:ok, remove_path(json, JsonPath.segments(Map.get(t, "field")))}
    end)
  end

  defp apply_one("json_rename", body, t) do
    from = JsonPath.segments(Map.get(t, "field"))
    to = JsonPath.segments(Map.get(t, "to"))

    with_json_object(body, fn json ->
      case JsonPath.fetch(json, from) do
        {:ok, _value} when from == to -> {:ok, json}
        {:ok, value} -> rename(json, from, to, value)
        :error -> {:skip, "field #{Enum.join(from, ".")} not found"}
      end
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

  defp decode_ordered(text), do: JsonPath.decode(text)

  defp encode_json(json) do
    case Jason.encode(json) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, error} -> {:skip, "result is not encodable as JSON (#{Exception.message(error)})"}
    end
  end

  defp remove_path(%OrderedObject{values: values} = object, [key]),
    do: %{object | values: Enum.reject(values, fn {k, _v} -> k == key end)}

  defp remove_path(%OrderedObject{} = object, [key | rest]) do
    case get_key(object, key) do
      {:ok, child} -> put_key(object, key, remove_path(child, rest))
      :error -> object
    end
  end

  defp remove_path(list, [segment | rest]) when is_list(list) do
    case {JsonPath.index(segment, list), rest} do
      {{:ok, i}, []} -> List.delete_at(list, i)
      {{:ok, i}, rest} -> List.update_at(list, i, &remove_path(&1, rest))
      {:error, _rest} -> list
    end
  end

  defp remove_path(other, _path), do: other

  # Within one object the key is renamed where it stands; anywhere else
  # the value is removed and set at its new path.
  defp rename(json, from, to, value) do
    {parent, [old]} = Enum.split(from, -1)

    case {Enum.split(to, -1), JsonPath.fetch(json, parent)} do
      {{^parent, [new]}, {:ok, %OrderedObject{}}} ->
        {:ok, rename_key(json, parent, old, new)}

      _other ->
        case JsonPath.put(remove_path(json, from), to, value) do
          {:ok, json} -> {:ok, json}
          {:error, reason} -> {:skip, reason}
        end
    end
  end

  # The path to the object exists (the caller fetched through it), and so
  # does `old` in it.
  defp rename_key(%OrderedObject{values: values} = object, [], old, new) do
    {:ok, value} = get_key(object, old)

    values =
      values
      |> Enum.reject(fn {k, _v} -> k == new end)
      |> List.keyreplace(old, 0, {new, value})

    %{object | values: values}
  end

  defp rename_key(%OrderedObject{} = object, [key | rest], old, new) do
    {:ok, child} = get_key(object, key)
    put_key(object, key, rename_key(child, rest, old, new))
  end

  defp rename_key(list, [segment | rest], old, new) when is_list(list) do
    {:ok, i} = JsonPath.index(segment, list)
    List.update_at(list, i, &rename_key(&1, rest, old, new))
  end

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

  defp value(t), do: to_string(Map.get(t, "value") || "")

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
