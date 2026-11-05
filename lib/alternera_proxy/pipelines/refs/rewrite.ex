defmodule AlterneraProxy.Pipelines.Refs.Rewrite do
  @moduledoc """
  Rewrites the places a list of references names (`Pipelines.Refs.rename/5`):

    * a `:location`, `:condition`, `:call_input` or `:declaration` in the map
      at its path: the key that holds the name (`"id"` of a step, `"key"`
      of a step output's key, a To row's included, `"store"` of a Store
      step, `"name"` of the rest), exact;
    * a `:template` in the text at its path, by the kind's pattern; kept only
      when the finder, run again on the result, finds the names it found
      before with `old` turned into `new` and nothing else changed, else the
      text is left as it was;
    * a `:lua` read by the step's plugin (`StepAnalysis.rename/4`), asked
      with the step's settings as they were; `:unknown`, or a place that is
      no step's settings, leaves them as they were.

  A step's own text goes first, so that the places inside its settings are
  rewritten on what the plugin returned. A place left as it was is returned
  with `{:uncertain, reason}`.
  """

  require Logger

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.VarRefs
  alias AlterneraProxy.Plugin.StepOutputs

  @structural [:location, :condition, :call_input, :declaration]

  @doc """
  `term` with `refs` (each naming `old` of `kind`) pointing at `new`:
  `{term, renamed, left}`.
  """
  @spec apply(term(), [Ref.t()], Ref.kind(), String.t(), String.t()) ::
          {term(), [Ref.t()], [Ref.t()]}
  def apply(term, refs, kind, old, new) do
    {lua, rest} = Enum.split_with(refs, &(&1.form == :lua))
    {templates, structural} = Enum.split_with(rest, &(&1.form == :template))

    {term, done, left} = rewrite_lua(term, lua, kind, old, new)
    {term, done_templates, left_templates} = rewrite_templates(term, templates, kind, old, new)

    {term, done_structural, left_structural} =
      rewrite_structural(term, structural, kind, old, new)

    {term, done ++ done_templates ++ done_structural, left ++ left_templates ++ left_structural}
  end

  # -- a step's own text ----------------------------------------------------------

  defp rewrite_lua(term, refs, kind, old, new) do
    refs
    |> Enum.group_by(& &1.path)
    |> Enum.reduce({term, [], []}, fn {settings_path, refs}, {term, done, left} ->
      case ask_plugin(term, settings_path, plugin_kind(kind, hd(refs)), old, new) do
        {:ok, settings} ->
          {Walk.update(term, settings_path, fn _settings -> settings end), done ++ refs, left}

        {:unknown, reason} ->
          {term, done, left ++ Enum.map(refs, &uncertain(&1, reason))}
      end
    end)
  end

  # What the plugin is asked to rename: a key of a step output is named
  # with its step and output, `{:own_output, output}` in the step that
  # gives it.
  defp plugin_kind(:step_output, %Ref{role: :write, scope: {_id, output}}),
    do: {:own_output, output}

  defp plugin_kind(:step_output, %Ref{scope: {id, output}}), do: {:step_output, id, output}
  defp plugin_kind(kind, _ref), do: kind

  defp ask_plugin(term, settings_path, kind, old, new) do
    with [_ | _] <- settings_path,
         {:ok, step} <- Walk.fetch(term, Enum.drop(settings_path, -1)),
         true <- Walk.step?(step) do
      case StepAnalysis.rename(step, kind, old, new) do
        {:ok, settings} when is_map(settings) -> {:ok, settings}
        :unknown -> {:unknown, "the script text could not be rewritten safely"}
      end
    else
      _no_step -> {:unknown, "the text is no step's whose plugin could rewrite it"}
    end
  end

  # -- templates --------------------------------------------------------------------

  defp rewrite_templates(term, refs, kind, old, new) do
    refs
    |> Enum.group_by(& &1.path)
    |> Enum.reduce({term, [], []}, fn {path, refs}, {term, done, left} ->
      with {:ok, text} when is_binary(text) <- Walk.fetch(term, path),
           {:ok, renamed} <- rename_text(text, refs, kind, old, new) do
        {Walk.update(term, path, fn _text -> renamed end), done ++ refs, left}
      else
        _left ->
          reason = "the template could not be rewritten safely"
          {term, done, left ++ Enum.map(refs, &uncertain(&1, reason))}
      end
    end)
  end

  defp rename_text(text, [ref | _refs], kind, old, new) do
    renamed = Regex.replace(pattern(kind, old, ref.scope), text, fn _all, lead -> lead <> new end)
    expected = Enum.map(text_names(kind, text, ref.scope), &if(&1 == old, do: new, else: &1))

    if text_names(kind, renamed, ref.scope) == expected,
      do: {:ok, renamed},
      else: :error
  end

  # The pattern of a template naming `old`; its one group is what stays in
  # front of the name.
  defp pattern(:step, old, _scope),
    do: ~r/(\$\{steps\.)#{Regex.escape(old)}(?=[.}])/

  defp pattern(:step_output, old, {id, output}),
    do:
      ~r/(\$\{steps\.#{Regex.escape(id)}\.#{Regex.escape(output)}\.)#{Regex.escape(old)}(?=[.}])/

  defp pattern(:var, old, _scope), do: ~r/(\$\{var\.)#{Regex.escape(old)}(?![A-Za-z0-9_-])/

  defp pattern(:context, old, _scope),
    do: ~r/(\$\{context\.)#{Regex.escape(old)}(?![A-Za-z0-9_])/

  defp pattern(:input, old, _scope), do: ~r/(\$\{input\.)#{Regex.escape(old)}(?![A-Za-z0-9_])/

  # What the finder of `kind` reads in a text, in order.
  defp text_names(:step, text, _scope),
    do: text |> StepOutputs.text_refs() |> Enum.map(&elem(&1, 0))

  defp text_names(:step_output, text, {id, output}),
    do:
      for(
        %{id: ^id, output: ^output, key: key} <- StepOutputs.sites(text),
        key != nil,
        do: key
      )

  defp text_names(:var, text, _scope), do: VarRefs.text_names(text)
  defp text_names(:context, text, _scope), do: ContextRefs.text_names(text)
  defp text_names(:input, text, _scope), do: CallInputs.text_names(text)

  # -- maps ---------------------------------------------------------------------------

  defp rewrite_structural(term, refs, kind, old, new) do
    Enum.reduce(refs, {term, [], []}, fn ref, {term, done, left} ->
      key = name_key(ref, kind)

      case Walk.fetch(term, ref.path) do
        {:ok, %{} = map} when is_map_key(map, key) ->
          if trimmed(Map.fetch!(map, key)) == old,
            do: {Walk.update(term, ref.path, &Map.put(&1, key, new)), done ++ [ref], left},
            else: {term, done ++ [ref], left}

        other ->
          Logger.warning(
            "Refs.Rewrite found no #{kind} #{inspect(old)} at #{inspect(ref.path)}: #{inspect(other)}"
          )

          {term, done, left ++ [uncertain(ref, "the place was not found")]}
      end
    end)
  end

  defp name_key(%Ref{form: form}, :step) when form in @structural, do: "id"
  defp name_key(%Ref{form: form}, :step_output) when form in @structural, do: "key"
  defp name_key(%Ref{form: :location}, :store), do: "store"
  defp name_key(_ref, _kind), do: "name"

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(other), do: other

  defp uncertain(ref, reason), do: %{ref | certainty: {:uncertain, reason}}
end
