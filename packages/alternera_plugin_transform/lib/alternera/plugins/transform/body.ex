defmodule Alternera.Plugins.Transform.Body do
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
  last. The body is edited through its document (`Plugin.JsonDoc`), not
  decoded and encoded again: only the values an action changes are
  written, compact, and the rest of the body keeps its bytes (its
  whitespace, `1.50`, `\\u00e9`). A key that appears twice in one object is
  kept twice; `json_set` changes its first occurrence and `json_remove`
  removes both.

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

  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugins.Transform.Regex, as: SafeRegex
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
    {body, _doc, skipped} = apply_with_doc(body, transformations, nil)
    {body, skipped}
  end

  @doc """
  `apply/2` from the body's JSON document, or the verdict that the body is
  not JSON (`Plugin.JsonDoc`), when the caller holds one for these very
  bytes, and nil when it does not: the JSON actions then edit it instead
  of scanning the body. Returns also what the new body has: the edited
  document after JSON actions, the verdict when the body is not JSON, nil
  after a text action (which replaces the bytes).
  """
  @spec apply_with_doc(binary(), [map()], JsonDoc.verdict() | nil) ::
          {binary(), JsonDoc.verdict() | nil, [skip()]}
  def apply_with_doc(body, transformations, doc)
      when is_binary(body) and is_list(transformations) do
    {body, doc, skipped} =
      Enum.reduce(transformations, {body, doc, []}, fn transformation, {body, doc, skipped} ->
        transformation = stringify(transformation)
        action = Map.get(transformation, "action")

        case apply_one(action, body, doc, transformation) do
          {:json, doc} ->
            {JsonDoc.text(doc), doc, skipped}

          {:ok, new_body, doc} ->
            {new_body, doc, skipped}

          {:skip, reason} ->
            {body, doc, [%{action: to_string(action), reason: reason} | skipped]}

          {:skip, reason, doc} ->
            {body, doc, [%{action: to_string(action), reason: reason} | skipped]}
        end
      end)

    {body, doc, Enum.reverse(skipped)}
  end

  @streaming ~w(replace append prepend)
  @json ~w(json_set json_remove json_rename json_merge)

  @doc "Whether every action edits JSON (`apply_doc/2` takes them)."
  @spec json_only?([map()]) :: boolean()
  def json_only?(transformations), do: Enum.all?(transformations, &(action_name(&1) in @json))

  @doc """
  JSON actions (`json_only?/1`) applied to a body's document, never its
  text: a document over a file is edited over it. The document they
  leave, and the actions skipped with their reasons, as `apply/2` gives
  them.
  """
  @spec apply_doc(JsonDoc.t(), [map()]) ::
          {JsonDoc.t(), [%{action: String.t(), reason: String.t()}]}
  def apply_doc(%JsonDoc{} = doc, transformations) do
    {doc, skipped} =
      Enum.reduce(transformations, {doc, []}, fn transformation, {doc, skipped} ->
        transformation = stringify(transformation)
        action = Map.get(transformation, "action")

        case apply_one(action, nil, doc, transformation) do
          {:json, doc} -> {doc, skipped}
          {:skip, reason, doc} -> {doc, [%{action: to_string(action), reason: reason} | skipped]}
          {:skip, reason} -> {doc, [%{action: to_string(action), reason: reason} | skipped]}
        end
      end)

    {doc, Enum.reverse(skipped)}
  end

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
  checks that first (`Plugin.streams/2`), and any other action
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

  defp validate_action(action, t) when action in ["replace", "append", "prepend"],
    do: text_value(action, "value", Map.get(t, "value"))

  defp validate_action("regex_replace", t) do
    with :ok <- text_value("regex_replace", "pattern", Map.get(t, "pattern")),
         :ok <- text_value("regex_replace", "replacement", Map.get(t, "replacement")) do
      case Map.get(t, "pattern") do
        pattern when pattern in [nil, ""] ->
          {:error, "regex_replace needs a pattern"}

        pattern ->
          case SafeRegex.compile(to_string(pattern)) do
            {:ok, _regex} ->
              replacement(Map.get(t, "replacement"))

            {:error, reason} ->
              {:error, "regex_replace pattern does not compile: #{inspect(reason)}"}
          end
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
    with :ok <- text_value("json_merge", "value", Map.get(t, "value")) do
      case decode_ordered(to_string(Map.get(t, "value") || "")) do
        {:ok, %OrderedObject{}} -> :ok
        _ -> {:error, "json_merge value must be a JSON object"}
      end
    end
  end

  defp validate_action(action, _t),
    do:
      {:error,
       "unknown body action #{inspect(action)}; expected one of #{Enum.join(@actions, ", ")}"}

  # A text action's value is text, or a number or boolean taken as its
  # text; a map or a list has no text, and `to_string/1` would raise on it
  # as the step runs.
  defp text_value(_action, _key, value)
       when is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value),
       do: :ok

  defp text_value(action, key, value),
    do: {:error, "#{action} #{key} must be text, not #{shape(value)}"}

  defp shape(value) when is_map(value), do: "an object"
  defp shape(value) when is_list(value), do: "a list"
  defp shape(value), do: inspect(value, limit: 3)

  defp replacement(nil), do: :ok

  defp replacement(replacement) do
    case SafeRegex.check_replacement(to_string(replacement)) do
      :ok -> :ok
      {:error, message} -> {:error, "regex_replace " <> message}
    end
  end

  ## Text

  defp apply_one("replace", _body, _doc, t), do: {:ok, value(t), nil}
  defp apply_one("append", body, _doc, t), do: {:ok, body <> value(t), nil}
  defp apply_one("prepend", body, _doc, t), do: {:ok, value(t) <> body, nil}

  # Through `Transform.Regex.safe_replace/3`: the pattern is tenant-authored and
  # runs on whole bodies, so it gets the same backtracking limit as every
  # other user pattern.
  defp apply_one("regex_replace", body, _doc, t) do
    pattern = to_string(Map.get(t, "pattern") || "")
    replacement = to_string(Map.get(t, "replacement") || "")

    case SafeRegex.safe_replace(pattern, body, replacement) do
      {:ok, new_body} ->
        {:ok, new_body, nil}

      {:error, reason} when reason in [:match_limit, :match_limit_recursion] ->
        {:skip, "pattern exceeded the backtracking limit"}

      # A template's resolved value the replacement syntax cannot take.
      {:error, {:replacement, message}} ->
        {:skip, message}

      {:error, _reason} ->
        {:skip, "pattern does not compile"}
    end
  end

  ## JSON

  # Through the body's document (`Plugin.JsonDoc`), built by the first
  # JSON action and edited by the ones after it until a text action
  # replaces the bytes.
  defp apply_one("json_set", body, doc, t) do
    with_json_object(body, doc, fn doc ->
      JsonDoc.put(
        doc,
        JsonPath.segments(Map.get(t, "field")),
        JsonPath.literal(Map.get(t, "value"))
      )
    end)
  end

  defp apply_one("json_remove", body, doc, t) do
    with_json_object(body, doc, &JsonDoc.remove(&1, JsonPath.segments(Map.get(t, "field"))))
  end

  defp apply_one("json_rename", body, doc, t) do
    from = JsonPath.segments(Map.get(t, "field"))
    to = JsonPath.segments(Map.get(t, "to"))

    with_json_object(body, doc, fn doc ->
      case JsonDoc.rename(doc, from, to) do
        {:error, :not_found} -> {:error, "field #{Enum.join(from, ".")} not found"}
        result -> result
      end
    end)
  end

  defp apply_one("json_merge", body, doc, t) do
    case decode_ordered(to_string(Map.get(t, "value") || "")) do
      {:ok, %OrderedObject{} = patch} -> with_json_object(body, doc, &JsonDoc.merge(&1, patch))
      _ -> {:skip, "merge value is not a JSON object"}
    end
  end

  defp apply_one(action, _body, _doc, _t), do: {:skip, "unknown action #{inspect(action)}"}

  # The body's document, opened by the first JSON action that finds none;
  # a body found not to be JSON is remembered as such (`JsonDoc.not_json/1`),
  # so the actions after it skip without scanning it again.
  defp with_json_object(body, nil, fun) do
    case JsonDoc.open(body) do
      {:ok, doc} -> with_json_object(body, doc, fun)
      {:error, :not_json} -> {:skip, "body is not JSON", JsonDoc.not_json(body)}
    end
  end

  defp with_json_object(_body, {:not_json, _source} = verdict, _fun),
    do: {:skip, "body is not JSON", verdict}

  defp with_json_object(_body, doc, fun) do
    if JsonDoc.object?(doc) do
      case fun.(doc) do
        {:ok, doc} -> {:json, doc}
        {:error, reason} -> {:skip, reason, doc}
      end
    else
      {:skip, "body is not a JSON object", doc}
    end
  end

  defp decode_ordered(text), do: JsonPath.decode(text)

  defp value(t), do: to_string(Map.get(t, "value") || "")

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
