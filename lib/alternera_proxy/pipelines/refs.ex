defmodule AlterneraProxy.Pipelines.Refs do
  @moduledoc """
  Every place a pipeline names a step, a step output, a variable, a context
  value, an input or inner parameter or a store, in one shape
  (`Refs.Ref`), and the one rename that rewrites them.

  `sites/2` asks the finder of the kind, each of which already answers the
  save checks with names alone and now reports its places too, so a
  reference form is recognised in one place:

    * `:step`, `:step_output`: `Plugin.StepOutputs.sites/2` (locations,
      `step` conditions and `${steps.…}` templates in any term) and a step's
      own text (`StepAnalysis.reads/1`, `StepOutputs.script_refs/1`);
    * `:var`: `VarRefs.sites/1`; `:context`: `ContextRefs.sites/1`;
      `:input`: `CallInputs.sites/1`; `:inner`: `Nesting.outer_sites/1`;
      `:store`: `StoreRefs.sites/1`;
    * the declarations of a pipeline, `declarations/2`
      (`Declarations.sites/1`, `ContextDeclarations.sites/1`).

  `rename/5` points the places that name `old` at `new` (`Refs.Rewrite`):
  a location, a condition or a declaration is rewritten in its map; a
  template by its pattern, kept only when the finder, run again on the
  text, finds the same names with `old` turned into `new`; a step's own
  text by its plugin (`StepAnalysis.rename/4`), which says `:unknown` when
  it cannot be sure. A place left as it was comes back with
  `{:uncertain, reason}`.
  """

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Rewrite
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.StoreRefs
  alias AlterneraProxy.Pipelines.VarRefs
  alias AlterneraProxy.Plugin.StepOutputs

  @kinds [:step, :step_output, :var, :context, :input, :inner, :store]

  @doc "The kinds of name `sites/2` finds."
  @spec kinds() :: [Ref.kind()]
  def kinds, do: @kinds

  @doc """
  Every place `term` names something of `kind`, in the finder's order.
  `:step`, `:step_output` and `:var` read any term (a pipeline's lists, a
  list of nodes, a step's settings); the other kinds a pipeline's lists.
  """
  @spec sites(term(), Ref.kind()) :: [Ref.t()]
  def sites(term, :step), do: step_sites(term, :step)
  def sites(term, :step_output), do: step_sites(term, :step_output)
  def sites(term, :var), do: VarRefs.sites(term)
  def sites(lists, :context), do: ContextRefs.sites(lists)
  def sites(lists, :input), do: CallInputs.sites(lists)
  def sites(lists, :inner), do: Nesting.outer_sites(lists)
  def sites(lists, :store), do: StoreRefs.sites(lists)

  @doc """
  The places `pipeline` declares a name of `kind`: its parameters
  (`:input`, `:inner`) and its context (`:context`).
  """
  @spec declarations(map(), :input | :inner | :context) :: [Ref.t()]
  def declarations(pipeline, :context), do: ContextDeclarations.sites(pipeline)

  def declarations(pipeline, kind) when kind in [:input, :inner],
    do: pipeline |> Declarations.sites() |> Enum.filter(&(&1.kind == kind))

  @doc "The names `sites` name, sorted and once each; a place that names none is left out."
  @spec names([Ref.t()]) :: [String.t()]
  def names(sites) do
    for(%Ref{name: name} <- sites, is_binary(name), uniq: true, do: name) |> Enum.sort()
  end

  @doc """
  `term` with every place that names `old` of `kind` pointing at `new`.
  `{:ok, term, renamed}`, or `{:partial, term, renamed, left}` when some
  places were left as they were (each `{:uncertain, reason}`): a text that
  could not be rewritten safely, and a place that may name any of the kind
  (`name` nil). Options: `:scope`, `{step_id, output}` of a `:step_output`
  (a key of that step's keyed output).

  A `:step_output` rename also takes the step that gives the key along
  when `term` holds it: its own text and declaration, by its plugin
  (`{:own_output, output}`), and its own To rows that copy the key. A
  script that reads the output is asked to follow the key
  (`{:step_output, id, output}`); one that reads the step whole, or
  reaches `steps` by a computed name, is left.
  """
  @spec rename(term(), Ref.kind(), String.t(), String.t(), keyword()) ::
          {:ok, term(), [Ref.t()]} | {:partial, term(), [Ref.t()], [Ref.t()]}
  def rename(term, kind, old, new, opts \\ [])

  def rename(term, _kind, same, same, _opts), do: {:ok, term, []}

  def rename(term, kind, old, new, opts)
      when kind in @kinds and is_binary(old) and is_binary(new) and old != "" do
    scope = Keyword.get(opts, :scope)
    found = sites(term, kind) ++ declared(term, kind)

    named = Enum.filter(found, &(&1.name == old and &1.scope == scope))
    {asked, unknown} = nameless(found, kind, scope)
    own = own_sites(term, kind, scope, old)

    {term, renamed, left} = Rewrite.apply(term, own ++ named ++ asked, kind, old, new)

    case left ++ unknown do
      [] -> {:ok, term, renamed}
      left -> {:partial, term, renamed, left}
    end
  end

  @doc """
  `term` (a pipeline's lists) with every place that reads the variable or
  input `name` (`from`, `:var` or `:input`) reading the `to` of that name
  instead: what moving steps into a pipeline of their own
  (`Mcp.PipelineExtract`) or a called pipeline's steps into its caller
  needs, since a called pipeline's variables are its own and its caller's
  values reach it as inputs.

  A `{"in": "vars"}` location becomes `{"in": "input"}` and back, a `var`
  condition an `input` one, a `${var.name}` template `${input.name}`. A
  script's read (`:lua`) is left, as is a place that may read any name;
  a Call or For each step's passed inputs are not reads. `{:ok, term,
  moved}`, or `{:partial, term, moved, left}`.
  """
  @spec retarget(map(), :var | :input, :var | :input, String.t()) ::
          {:ok, map(), [Ref.t()]} | {:partial, map(), [Ref.t()], [Ref.t()]}
  def retarget(term, from, to, name)
      when from in [:var, :input] and to in [:var, :input] and from != to and is_binary(name) do
    found =
      for ref <- sites(term, from),
          ref.role == :read,
          ref.form != :call_input,
          ref.name in [name, nil],
          do: ref

    {term, moved, left} =
      Enum.reduce(found, {term, [], []}, fn ref, {term, moved, left} ->
        case retarget_at(term, ref, from, to, name) do
          {:ok, term} -> {term, moved ++ [ref], left}
          :error -> {term, moved, left ++ [retarget_left(ref)]}
        end
      end)

    if left == [], do: {:ok, term, moved}, else: {:partial, term, moved, left}
  end

  @location_in %{var: "vars", input: "input"}
  @condition_type %{var: "var", input: "input"}

  defp retarget_at(_term, %Ref{name: nil}, _from, _to, _name), do: :error

  defp retarget_at(term, %Ref{form: :location, path: path}, from, to, _name) do
    case Walk.fetch(term, path) do
      {:ok, %{"in" => in_} = map} when in_ == :erlang.map_get(from, @location_in) ->
        {:ok, Walk.update(term, path, fn _ -> Map.put(map, "in", @location_in[to]) end)}

      _other ->
        :error
    end
  end

  defp retarget_at(term, %Ref{form: :condition, path: path}, from, to, _name) do
    case Walk.fetch(term, path) do
      {:ok, %{"type" => type} = map} when type == :erlang.map_get(from, @condition_type) ->
        {:ok, Walk.update(term, path, fn _ -> Map.put(map, "type", @condition_type[to]) end)}

      _other ->
        :error
    end
  end

  defp retarget_at(term, %Ref{form: :template, path: path}, from, to, name) do
    {prefix, follow} = template_form(from)
    {new_prefix, _} = template_form(to)
    pattern = Regex.compile!("\\$\\{" <> prefix <> "\\." <> Regex.escape(name) <> follow)

    with {:ok, text} when is_binary(text) <- Walk.fetch(term, path),
         true <- Regex.match?(pattern, text) do
      moved = Regex.replace(pattern, text, "${" <> new_prefix <> "." <> name)
      {:ok, Walk.update(term, path, fn _ -> moved end)}
    else
      _other -> :error
    end
  end

  defp retarget_at(_term, _ref, _from, _to, _name), do: :error

  # The template's word and what may not follow the name: a variable's
  # name may hold a dash, an input's may not.
  defp template_form(:var), do: {"var", "(?![A-Za-z0-9_-])"}
  defp template_form(:input), do: {"input", "(?![A-Za-z0-9_])"}

  defp retarget_left(%Ref{certainty: {:uncertain, _}} = ref), do: ref

  defp retarget_left(%Ref{form: :lua} = ref),
    do: %{ref | certainty: {:uncertain, "a script's read is not rewritten"}}

  defp retarget_left(ref),
    do: %{ref | certainty: {:uncertain, "the place could not be rewritten"}}

  # The places that name no name: a script reading the scoped output, whose
  # plugin is asked to follow the key, and the rest, left uncertain (a
  # script reading the step whole or any step, a node using any name).
  defp nameless(found, :step_output, {id, _output} = scope) do
    {asked, rest} =
      found
      |> Enum.filter(&is_nil(&1.name))
      |> Enum.split_with(&(&1.form == :lua and &1.scope == scope and &1.certainty == :certain))

    {asked, Enum.filter(rest, &(&1.scope in [nil, {id, nil}]))}
  end

  defp nameless(found, _kind, _scope), do: {[], Enum.filter(found, &is_nil(&1.name))}

  # The step that gives a renamed key, when `term` holds it: its own text
  # and declaration (its plugin's, `{:own_output, output}`) and its To rows
  # that copy the key.
  defp own_sites(term, :step_output, {id, output}, old) do
    index = Walk.index(term)

    for {path, step} <- Walk.steps(term),
        Walk.step_id(step) == id,
        settings_key = Walk.settings_key(step),
        site <- own_step_sites(step, path ++ [settings_key], output, old),
        do: place(%{site | scope: {id, output}}, index)
  end

  defp own_sites(_term, _kind, _scope, _old), do: []

  defp own_step_sites(step, settings_path, output, old) do
    text = %Ref{kind: :step_output, path: settings_path, form: :lua, role: :write}

    rows =
      case step |> Walk.fetch_settings() |> Walk.field("targets") do
        rows when is_list(rows) ->
          for {%{} = row, index} <- Enum.with_index(rows),
              Walk.field(row, "output") == output,
              is_binary(Walk.field(row, "key")) and String.trim(Walk.field(row, "key")) == old,
              do: %Ref{
                kind: :step_output,
                name: old,
                path: settings_path ++ [Walk.key_in(Walk.fetch_settings(step), "targets"), index],
                form: :location,
                role: :write
              }

        _none ->
          []
      end

    if StepAnalysis.renames?(step), do: [text | rows], else: rows
  end

  # A pipeline's declarations, when `term` is one (it holds them).
  defp declared(term, kind) when kind in [:input, :inner, :context] and is_map(term),
    do: declarations(term, kind)

  defp declared(_term, _kind), do: []

  # -- steps and their outputs ----------------------------------------------------

  defp step_sites(term, kind) do
    index = Walk.index(term)

    structural =
      for site <- StepOutputs.sites(term),
          ref = step_ref(kind, site, site.path, site.form),
          ref != nil,
          do: place(ref, index)

    lua =
      for {path, step} <- Walk.steps(term),
          ref <- lua_refs(kind, step, path ++ [Walk.settings_key(step)]),
          do: place(ref, index)

    structural ++ lua
  end

  defp step_ref(:step, %{id: id}, path, form),
    do: %Ref{kind: :step, name: id, path: path, form: form, role: :read}

  # A key of a keyed output: a place that names an output and a key in it.
  defp step_ref(:step_output, %{id: id, output: output, key: key}, path, form)
       when is_binary(output) and is_binary(key),
       do: %Ref{
         kind: :step_output,
         name: key,
         scope: {id, output},
         path: path,
         form: form,
         role: :read
       }

  defp step_ref(:step_output, _site, _path, _form), do: nil

  # What a step's own text reads of a step's outputs, which names no key:
  # its plugin follows a key of the output it reads (`rename/4`); a step
  # read whole is uncertain.
  defp lua_ref(:step, id, _output, path),
    do: %Ref{kind: :step, name: id, path: path, form: :lua, role: :read}

  defp lua_ref(:step_output, id, nil, path),
    do: %Ref{
      kind: :step_output,
      scope: {id, nil},
      path: path,
      form: :lua,
      role: :read,
      certainty: {:uncertain, "the script reads the step #{id} whole"}
    }

  defp lua_ref(:step_output, id, output, path),
    do: %Ref{kind: :step_output, scope: {id, output}, path: path, form: :lua, role: :read}

  # What a step's own text reads of the steps, by its plugin's analysis.
  defp lua_refs(kind, step, path) do
    case step |> StepAnalysis.reads() |> StepOutputs.script_refs() do
      {:ok, pairs} ->
        pairs
        |> Enum.uniq()
        |> Enum.map(fn {id, output} -> lua_ref(kind, id, output, path) end)

      :unknown ->
        [
          %Ref{
            kind: kind,
            path: path,
            form: :lua,
            role: :read,
            certainty: {:uncertain, "the script reaches steps by a computed name"}
          }
        ]
    end
  end

  @doc false
  # The section and node of the place `ref.path` leads into (`Walk.index/1`).
  @spec place(Ref.t(), map()) :: Ref.t()
  def place(%Ref{} = ref, index) do
    case Walk.place(index, ref.path) do
      nil -> ref
      entry -> %{ref | section: entry.section, node: entry.label}
    end
  end
end
