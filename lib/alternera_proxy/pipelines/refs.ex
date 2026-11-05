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
  (`name` nil). Options: `:scope`, the step id of a `:step_output`.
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

    unknown =
      Enum.filter(found, &(is_nil(&1.name) and (kind != :step_output or &1.scope == scope)))

    {term, renamed, left} = Rewrite.apply(term, named, kind, old, new)

    case left ++ unknown do
      [] -> {:ok, term, renamed}
      left -> {:partial, term, renamed, left}
    end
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
          ref = step_ref(kind, site.id, site.output, site.path, site.form),
          ref != nil,
          do: place(ref, index)

    lua =
      for {path, step} <- Walk.steps(term),
          ref <- lua_refs(kind, step, path ++ [Walk.settings_key(step)]),
          do: place(ref, index)

    structural ++ lua
  end

  defp step_ref(:step, id, _output, path, form),
    do: %Ref{kind: :step, name: id, path: path, form: form, role: :read}

  defp step_ref(:step_output, _id, nil, _path, _form), do: nil

  defp step_ref(:step_output, id, output, path, form),
    do: %Ref{kind: :step_output, name: output, scope: id, path: path, form: form, role: :read}

  # What a step's own text reads of the steps, by its plugin's analysis.
  defp lua_refs(kind, step, path) do
    case step |> StepAnalysis.reads() |> StepOutputs.script_refs() do
      {:ok, pairs} ->
        pairs
        |> Enum.uniq()
        |> Enum.flat_map(fn {id, output} ->
          case step_ref(kind, id, output, path, :lua) do
            nil -> []
            ref -> [ref]
          end
        end)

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
