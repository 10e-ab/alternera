defmodule AlterneraProxy.Pipelines.StepRefs do
  @moduledoc """
  The references a pipeline makes to its own steps by id
  (`Plugin.StepOutputs`), rewritten when a step's id changes, so that
  renaming a step keeps everything that reads it pointing at it. A wrapper
  over `Pipelines.Refs` for kind `:step`:

    * a step output location, `%{"in" => "steps", "id" => id, …}`, in any
      plugin's settings (a From, a source, a To list's row);
    * a `step` condition, `%{"type" => "step", "id" => id, …}`, of a
      branch, a catch or a cache;
    * a template, `${steps.<id>}` and `${steps.<id>.…}`, in any text;
    * what a step's own text reads (a Script's `steps["<id>"]` and
      `steps.<id>`), rewritten by its plugin
      (`c:AlterneraProxy.Plugin.Provisional.Analysis.rename/4`), which is
      asked only for a step: a map naming its plugin and its settings.
      Settings alone, without their step, keep their text as it is, and so
      does a script whose plugin cannot say that the rewrite is safe.

  `rename/3` walks any term (a settings map, a condition, a whole list of
  nodes) and leaves a step's own id alone: a map naming a plugin is a
  step, and its `"id"` is its own. A step id read some other way (a
  script that builds it, `steps[name]`) is not found.
  """

  alias AlterneraProxy.Pipelines.Refs

  @doc "`term` with every reference to step `old` pointing at `new` instead."
  @spec rename(term(), String.t(), String.t()) :: term()
  def rename(term, old, new) when is_binary(old) and is_binary(new) and old != "" do
    case Refs.rename(term, :step, old, new) do
      {:ok, renamed, _refs} -> renamed
      {:partial, renamed, _refs, _left} -> renamed
    end
  end

  def rename(term, _old, _new), do: term

  @doc "Whether `term` refers to step `id` in any of the ways `rename/3` rewrites."
  @spec refers?(term(), String.t()) :: boolean()
  def refers?(term, id) when is_binary(id) and id != "",
    do: term |> Refs.sites(:step) |> Enum.any?(&(&1.name == id))

  def refers?(_term, _id), do: false
end
