defmodule AlterneraProxy.Pipelines.StepRefs do
  @moduledoc """
  The references a pipeline makes to its own steps by id
  (`Plugin.StepOutputs`), rewritten when a step's id changes, so that
  renaming a step keeps everything that reads it pointing at it:

    * a step output location, `%{"in" => "steps", "id" => id, …}`, in any
      plugin's settings (a From, a source, a To list's row);
    * a `step` condition, `%{"type" => "step", "id" => id, …}`, of a
      branch, a catch or a cache;
    * a template, `${steps.<id>}` and `${steps.<id>.…}`, in any text;
    * in a script's source (a text under `"source"`, the one plugin
      setting that holds Lua), `steps["<id>"]`, `steps['<id>']` and, for
      an id that is a Lua name, `steps.<id>`. Other text that merely
      mentions `steps.<id>` (a Respond body, a header value) is left as
      it is.

  `rename/3` walks any term (a settings map, a condition, a whole list of
  nodes) and leaves a step's own id alone: a map naming a plugin is a
  step, and its `"id"` is its own. A step id read some other way (a
  script that builds it, `steps[name]`) is not found.
  """

  @doc "`term` with every reference to step `old` pointing at `new` instead."
  @spec rename(term(), String.t(), String.t()) :: term()
  def rename(term, old, new) when is_binary(old) and is_binary(new) and old != "" do
    if old == new, do: term, else: walk(term, old, new, {templates(old), lua(old)})
  end

  def rename(term, _old, _new), do: term

  @doc "Whether `term` refers to step `id` in any of the ways `rename/3` rewrites."
  @spec refers?(term(), String.t()) :: boolean()
  def refers?(term, id) when is_binary(id) and id != "",
    do: rename(term, id, id <> "\u0000") != term

  def refers?(_term, _id), do: false

  defp walk(%{"in" => "steps", "id" => old} = map, old, new, patterns),
    do: map |> Map.put("id", new) |> walk_values(old, new, patterns)

  defp walk(%{"type" => "step", "id" => old} = map, old, new, patterns)
       when not is_map_key(map, "plugin"),
       do: map |> Map.put("id", new) |> walk_values(old, new, patterns)

  defp walk(%_{} = struct, _old, _new, _patterns), do: struct

  defp walk(%{} = map, old, new, patterns), do: walk_values(map, old, new, patterns)

  defp walk(list, old, new, patterns) when is_list(list),
    do: Enum.map(list, &walk(&1, old, new, patterns))

  defp walk(text, _old, new, {templates, _lua}) when is_binary(text),
    do: replace(text, templates, new)

  defp walk(other, _old, _new, _patterns), do: other

  # A step's own `"id"` (a map naming a plugin) is kept; every other value
  # is walked.
  defp walk_values(map, old, new, patterns) do
    Map.new(map, fn
      {"id", value} when is_map_key(map, "plugin") ->
        {"id", value}

      {"source", lua} when is_binary(lua) ->
        {"source", replace(lua, elem(patterns, 0) ++ elem(patterns, 1), new)}

      {key, value} ->
        {key, walk(value, old, new, patterns)}
    end)
  end

  defp replace(text, patterns, new) do
    if String.contains?(text, "steps"),
      do:
        Enum.reduce(patterns, text, fn {regex, to}, acc -> Regex.replace(regex, acc, to.(new)) end),
      else: text
  end

  # ${steps.<id>} and ${steps.<id>.…}, in any text.
  defp templates(old),
    do: [{~r/\$\{steps\.#{Regex.escape(old)}(?=[.}])/, &"${steps.#{&1}"}]

  # A script's reads, in its source only.
  defp lua(old) do
    quoted = Regex.escape(old)

    # steps["<id>"] and steps['<id>']
    [{~r/\bsteps\[(["'])#{quoted}\1\]/, &"steps[\"#{&1}\"]"}] ++
      if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, old),
        # steps.<id>, not inside a template (handled above), not a field
        # of something else (`x.steps.id`) and not a longer name; a new id
        # that is no Lua name is indexed instead.
        do: [{~r/(?<![{\w.])\bsteps\.#{quoted}(?![A-Za-z0-9_])/, &lua_field/1}],
        else: []
  end

  defp lua_field(new) do
    if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, new),
      do: "steps.#{new}",
      else: "steps[\"#{new}\"]"
  end
end
