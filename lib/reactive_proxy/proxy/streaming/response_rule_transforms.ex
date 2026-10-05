defmodule ReactiveProxy.Proxy.Streaming.ResponseRuleTransforms do
  @moduledoc """
  Duplicate-preserving, casing-preserving application of routing-rule
  response transformations to an H1 response header LIST.

  `RoutingRuleTransformer.apply_response_transformations/2` operates on a
  scalar header MAP, which can't represent duplicate header names.
  Naively collapsing the list into a map and back would silently drop
  every repeated header after the first — `Set-Cookie` being the common
  victim (a session-handling bug) — and rewrite header-name casing.

  This module avoids both: it feeds the transformer a (first-wins,
  downcased-key) scalar map but only ADOPTS the transformer's output for
  keys it actually changed, added, or removed. Every original header the
  rules left alone is preserved verbatim — duplicates and original
  casing included. For a CHANGED key the new value is applied to the
  FIRST occurrence only (under its original-cased name — the transformer
  saw the first-wins value) and any further duplicate instances pass
  through verbatim. Removed keys drop all instances; pure additions are
  appended at the end under their downcased names.

  `Content-Length` and `Transfer-Encoding` are not a rule's to change: the
  body is relayed with the framing the upstream announced, so both keep the
  upstream's value, or stay absent.

  Shared by the streaming response paths (H1→H1 pool forwarder, the
  bridge translators, and the holder codec) so they can't drift.
  """

  import Kernel, except: [apply: 2]

  require Logger

  alias ReactiveProxy.Proxy.RoutingRuleTransformer

  @type h1_headers :: [{String.t(), String.t()}]

  @framing_headers ["content-length", "transfer-encoding"]

  @doc """
  Apply `applied_rules`' response transformations to `h1_headers`.

  * `h1_headers` — `[{name, value}]` with original casing and possible
    duplicate names.
  * `applied_rules` — rule structs/maps ALREADY filtered to those that
    carry non-empty `response_transformations` (the caller does the
    filtering; an empty list is a verbatim passthrough).

  Returns the transformed header list. A transformer crash is logged and
  the original list is returned unchanged (fail-open, matching the
  in-translator behavior this was extracted from).
  """
  @spec apply(h1_headers(), [map()]) :: h1_headers()
  def apply(h1_headers, applied_rules) when applied_rules == [], do: h1_headers

  def apply(h1_headers, applied_rules) when is_list(applied_rules) do
    # Pairs with stringified values, plus a first-wins downcased-key scalar
    # map — the only view the transformer can consume.
    orig_pairs =
      Enum.map(h1_headers, fn {k, v} -> {to_string(k), header_value_to_string(v)} end)

    orig_map =
      Enum.reduce(orig_pairs, %{}, fn {k, v}, acc ->
        Map.put_new(acc, String.downcase(k), v)
      end)

    # `:status` / `:body` are never consulted by header transformations
    # (variable resolution reads neither), so the map carries inert
    # placeholders.
    response_map = %{headers: orig_map, status: nil, body: <<>>}

    transformed =
      try do
        RoutingRuleTransformer.apply_response_transformations(response_map, applied_rules)
      rescue
        e ->
          Logger.warning(
            "[ResponseRuleTransforms] response transformation error: " <>
              Exception.format(:error, e, __STACKTRACE__)
          )

          response_map
      end

    tmap =
      (transformed.headers || %{})
      |> Enum.reduce(%{}, fn {k, v}, acc ->
        Map.put(acc, String.downcase(to_string(k)), header_value_to_string(v))
      end)
      |> pin_framing_headers(orig_map)

    # Keys the transform added or whose value it changed (vs the first-wins
    # `orig_map` value).
    changed = tmap |> Enum.filter(fn {k, v} -> Map.get(orig_map, k) != v end) |> Map.new()
    # Keys present originally but removed by the transform.
    removed_keys = Map.keys(orig_map) -- Map.keys(tmap)
    # Changed keys that did NOT exist originally — pure additions.
    added_keys = Map.keys(changed) -- Map.keys(orig_map)

    # Walk the original pairs once, preserving order, duplicates, and the
    # original casing. For a CHANGED key we apply the new value to the FIRST
    # occurrence only (the transformer saw the first-wins value) and keep any
    # further duplicate instances verbatim — otherwise a rule touching a
    # repeated header like `Set-Cookie` would collapse all of its values to
    # one, breaking session management. Removed keys drop all instances;
    # untouched keys pass through.
    {rebuilt, _applied} =
      Enum.flat_map_reduce(orig_pairs, MapSet.new(), fn {k, v}, applied ->
        dk = String.downcase(k)

        cond do
          dk in removed_keys ->
            {[], applied}

          Map.has_key?(changed, dk) and not MapSet.member?(applied, dk) ->
            {[{k, Map.fetch!(changed, dk)}], MapSet.put(applied, dk)}

          true ->
            {[{k, v}], applied}
        end
      end)

    added_pairs = Enum.map(added_keys, fn k -> {k, Map.fetch!(changed, k)} end)
    rebuilt ++ added_pairs
  end

  # The body is relayed with the framing the upstream's head announced. A
  # rule that changed, removed or added `Content-Length` or
  # `Transfer-Encoding` in the head the client receives would make the head
  # and the body disagree, so both keep the upstream's value, or stay absent,
  # whatever a rule says. The request side does the same
  # (`H1PoolForwarder.refuse_framing_header_mutations/2`).
  defp pin_framing_headers(tmap, orig_map) do
    Enum.reduce(@framing_headers, tmap, fn key, acc ->
      original = Map.get(orig_map, key)

      if Map.get(acc, key) != original do
        Logger.warning(
          "[ResponseRuleTransforms] rule changed framing header #{key}; kept the " <>
            "upstream's (framing cannot be rule-mutated)"
        )
      end

      if is_nil(original), do: Map.delete(acc, key), else: Map.put(acc, key, original)
    end)
  end

  defp header_value_to_string([v]) when is_binary(v), do: v
  defp header_value_to_string([v]), do: to_string(v)
  defp header_value_to_string(v) when is_binary(v), do: v
  defp header_value_to_string(vs) when is_list(vs), do: Enum.map_join(vs, ", ", &to_string/1)
  defp header_value_to_string(v), do: to_string(v)
end
