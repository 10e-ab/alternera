defmodule AlterneraProxyWeb.Components.CacheOutcome do
  @moduledoc """
  What a response cache's outcome says, in words, for the executions
  (`PipelineExecutionComponents.step_outcomes/1`) and the flow's canvas
  (`PipelinesLive.FlowState`): a cache container's (`outcome` `hit`,
  `miss` or `bypass`, with `cache`), a Response cache step's
  (`Plugins.ResponseCache`, its `summary.cache`) and its Close's
  (`Constructs.Close`, `summary.cache` with `kept` or a `reason`), as the
  runner records them (`Pipelines.Runner`). Pure.
  """

  alias AlterneraProxy.Pipelines.StepAnalysis

  @reasons %{
    "key_unresolved" => "the key did not resolve",
    "skip_lookup" => "skip_lookup_when held: the entry was refreshed",
    "store_when_false" => "store_when did not hold",
    "error" => "a step failed",
    "body_unheld" => "the body was not held",
    "too_large" => "the entry was over the limits",
    "wait_timeout" => "waited for another fill too long",
    "aborted" => "the fill it waited for was given up",
    "dry_run" => "a dry run looks up only",
    "head" => "a HEAD is answered from an entry but never stores one",
    "secret" => "a step wrote a secret reference",
    "unavailable" => "no tenant or pipeline to keep it under",
    "test_run" => "a pipeline test without a store of its own reads nothing",
    "method" => "only GET and HEAD are looked up",
    "authorization" => "the request carries credentials",
    "partial_content" => "a partial response (206) is never kept",
    "status" => "the status is not one the response rules keep",
    "event_stream" => "an event stream is never kept",
    "set_cookie" => "the response sets a cookie"
  }

  @doc "A cache's reason (`reason`, `skipped_write`) in words; an unknown one as it is."
  @spec reason(term()) :: String.t()
  def reason(reason), do: Map.get(@reasons, to_string(reason), to_string(reason))

  @doc """
  The note beside a lookup's outcome (`status` hit, miss or bypass, with
  the cache's details): how old the entry it replayed was, why it was
  bypassed, why nothing was written, that cached entries were ignored,
  and the key. Nil when there is nothing to say.
  """
  @spec note(String.t(), map()) :: String.t() | nil
  def note(status, %{} = cache) do
    [
      case {status, get(cache, :age_s)} do
        {"hit", age} when is_integer(age) -> "#{age} s old"
        _other -> nil
      end,
      get(cache, :ignored) == true && "cached entries ignored",
      get(cache, :reason) && reason(get(cache, :reason)),
      get(cache, :skipped_write) != get(cache, :reason) &&
        skipped_write(get(cache, :skipped_write)),
      get(cache, :key) && "key #{String.slice(to_string(get(cache, :key)), 0, 120)}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "; ")
    end
  end

  def note(_status, _cache), do: nil

  # A container's dry run says only that it skipped the write; a step
  # says why (`Runner`'s `step_cache_info/2`).
  defp skipped_write(nil), do: nil
  defp skipped_write(false), do: nil
  defp skipped_write(dry) when dry in [true, "dry_run"], do: "not stored (dry run)"
  defp skipped_write(why), do: "not stored: #{reason(why)}"

  @doc """
  What a Response cache step or its Close shows of its outcome, from its
  plugin, its recorded outcome and its summary: `%{outcome:, label:,
  note:}`, the badge's outcome (a lookup's `hit`, `miss` or `bypass`; a
  Close keeps its own), the canvas pill's text and the note beside the
  badge. Nil for any other step, and for one that failed or did not run.
  """
  @spec step(term(), String.t(), term()) ::
          %{outcome: String.t(), label: String.t(), note: String.t() | nil} | nil
  def step(plugin, outcome, summary)

  def step(plugin, outcome, %{} = summary) when outcome in ["applied", "responded"] do
    with %{} = cache <- get(summary, :cache),
         status when is_binary(status) <- to_status(get(cache, :status)) do
      cond do
        to_string(plugin) == "close" -> close(outcome, status, cache)
        StepAnalysis.response_cache?(to_string(plugin)) -> lookup(status, cache)
        true -> nil
      end
    else
      _none -> nil
    end
  end

  def step(_plugin, _outcome, _summary), do: nil

  # A Close stored the response, or did not and says why. A dry run (a
  # preview, the match tester) never writes one, which says nothing about
  # the response rules: it reads "not stored (preview)", not as refused.
  defp lookup(status, cache), do: %{outcome: status, label: status, note: note(status, cache)}

  defp close(outcome, status, cache) do
    cond do
      get(cache, :kept) == true ->
        %{outcome: outcome, label: "stored", note: "stored the response (#{status})"}

      to_string(get(cache, :reason)) == "dry_run" ->
        %{
          outcome: "bypass",
          label: "not stored (preview)",
          note: "a preview never stores a response: on traffic the response rules decide"
        }

      reason = get(cache, :reason) ->
        %{outcome: "bypass", label: "not stored", note: "not stored: #{reason(reason)}"}

      true ->
        %{outcome: "bypass", label: "not stored", note: "nothing stored: the lookup was bypassed"}
    end
  end

  defp to_status(status) when status in ["hit", "miss", "bypass"], do: status
  defp to_status(status) when status in [:hit, :miss, :bypass], do: Atom.to_string(status)
  defp to_status(_status), do: nil

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
