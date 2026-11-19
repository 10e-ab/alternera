defmodule AlterneraProxy.Testing.StubDiff do
  @moduledoc """
  The one diff every judge of a staleness candidate uses (the checker
  `Workers.TestStalenessChecker`, the sweeper `Testing.CandidateSweeper`),
  so they agree on what changed: `generate/3` of a mock or a pipeline
  test's stub (`Testing.StubView`) against a newer exchange, in
  `ResponseDiffer.generate_diff/3`'s shape.

  A mock, and a stub whose test compares in full
  (`Testing.StubStaleness`, `"compare" => "full"`), get
  `ResponseDiffer.generate_diff/3` unchanged. A stub whose test compares
  its structure, the default, is compared on its shape alone, since its
  values (a database row, the result of an upsert) change with every call:

    * the status: the same gate as the full diff (statuses the rules do
      not call one outcome get its `status_only` diff, nothing below), and
      `status_code_changed` only for another status class;
    * the content type's family (`ResponseComparability.body_kind/1`):
      when it moved, one `content-type` entry in `headers_diff` and no
      body comparison;
    * the JSON key paths one body has and the other lacks
      (`BodyPaths.structure_change/2`, array indexes collapsed), never a
      value; a path the ignore rules cover (`IgnoreRuleMatcher
      .body_path_ignored?/2`) is left out. A body that is not JSON is not
      compared;
    * the watched headers (`watched_headers/1`), by presence: one appearing
      or disappearing is in `headers_diff` (`"added"` / `"removed"`), a new
      value never is. No other header is compared.

  Its `diff_summary` says `"comparison" => "structure"` with the paths
  (`"paths_added"`, `"paths_removed"`) and the counts the ignore rules'
  granular options read (`fields_added`, `fields_removed`); the
  `response_diff` lists the paths as `+ $.path` / `- $.path` lines. It
  holds no value, so `DismissedChanges.exchange_fingerprint/5` makes a
  values-free fingerprint of it and the same added path is the same
  change from every exchange.

  The exchange's response headers are taken as the upstream sent them
  (`TestFromExchange.pre_pipeline_response_headers/1`), as the stub
  holds them.
  """

  require Logger

  alias AlterneraProxy.Testing.BodyPaths
  alias AlterneraProxy.Testing.IgnoreRuleMatcher
  alias AlterneraProxy.Testing.ResponseComparability, as: Comparability
  alias AlterneraProxy.Testing.ResponseDiffer
  alias AlterneraProxy.Testing.StubHeaderReads
  alias AlterneraProxy.Testing.StubStaleness
  alias AlterneraProxy.Testing.StubView
  alias AlterneraProxy.Testing.TestFromExchange

  @comparison "structure"

  @doc "The `diff_summary` comparison of a structure-only diff."
  @spec comparison() :: String.t()
  def comparison, do: @comparison

  @doc "Whether `diff_result` (or its summary) is a structure-only diff."
  @spec structure?(map() | nil) :: boolean()
  def structure?(%{diff_summary: summary}), do: structure?(summary)
  def structure?(%{"comparison" => @comparison}), do: true
  def structure?(_other), do: false

  @doc "Whether `owner` (a mock or a `StubView`) is compared on its structure."
  @spec structure_only?(map()) :: boolean()
  def structure_only?(%StubView{staleness: setting}),
    do: StubStaleness.compare(setting) == @comparison

  def structure_only?(_mock), do: false

  @doc """
  `view` with its `watched_headers` read (`watched_headers/1`), once for a
  run that compares it with many exchanges. A mock, or a view that has
  them, is returned as it is.
  """
  @spec prepare(map()) :: map()
  def prepare(%StubView{watched_headers: nil} = view),
    do: %{view | watched_headers: watched_headers(view)}

  def prepare(owner), do: owner

  @doc """
  The response headers of `view`'s answer a structure comparison watches,
  lower-case and sorted: those the pipelines read
  (`StubHeaderReads.for_stub/3`) and those its test's `staleness` adds.
  """
  @spec watched_headers(StubView.t()) :: [String.t()]
  def watched_headers(%StubView{watched_headers: headers}) when is_list(headers), do: headers

  def watched_headers(%StubView{} = view) do
    detected = StubHeaderReads.for_stub(view, view.pipeline_id, view.tenant_id).headers
    added = StubStaleness.user_headers(view.staleness, view, view.pipeline_id)
    (detected ++ added) |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  The diff of `owner` against `exchange` under `rules` (the merged ignore
  rules, `IgnoreRuleMatcher.merge_ignore_rules/2`), as the module doc says.
  """
  @spec generate(map(), map(), map()) :: map()
  def generate(owner, exchange, rules \\ %{}) do
    if structure_only?(owner),
      do: structure_diff(owner, exchange, rules),
      else: ResponseDiffer.generate_diff(owner, exchange, rules)
  end

  defp structure_diff(view, exchange, rules) do
    exchange = upstream_answer(exchange)

    if Comparability.statuses_comparable?(view.status_code, exchange.status_code, rules) do
      compare_structure(view, exchange, rules)
    else
      # The status gate's own diff: nothing below the status is compared.
      ResponseDiffer.generate_diff(view, exchange, rules)
    end
  end

  # The exchange as the upstream answered it, before any response step: its
  # headers, status and content type (`OriginalResponse`). A sample whose
  # answer a pipeline replaced (`upstream: "replaced"`) is compared on the
  # upstream's answer, never on the pipeline's own (as a stub records it,
  # `PipelineTestFromExchange`).
  defp upstream_answer(exchange) do
    headers = TestFromExchange.pre_pipeline_response_headers(exchange)

    exchange
    |> Map.put(:response_headers, headers)
    |> Map.put(:status_code, original_status(exchange))
    |> Map.put(
      :response_content_type,
      header(headers, "content-type") || Map.get(exchange, :response_content_type)
    )
  end

  defp original_status(exchange) do
    case Map.get(exchange, :original_response) do
      %{} = original -> to_status(original["status"] || original[:status]) || exchange.status_code
      _none -> exchange.status_code
    end
  end

  defp to_status(status) when is_integer(status), do: status

  defp to_status(status) when is_binary(status) do
    case Integer.parse(status) do
      {code, ""} -> code
      _other -> nil
    end
  end

  defp to_status(_none), do: nil

  defp header(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  defp compare_structure(view, exchange, rules) do
    watched =
      headers_presence(watched_headers(view), view.response_headers, exchange.response_headers)

    {headers, body} =
      if Comparability.bodies_comparable?(
           view.response_content_type,
           exchange.response_content_type
         ),
         do: {watched, body_change(view, exchange, rules)},
         else: {Map.merge(watched, content_type_change(view, exchange)), :not_compared}

    %{
      status_code_changed:
        Comparability.status_class(view.status_code) !=
          Comparability.status_class(exchange.status_code),
      status_code_old: view.status_code,
      status_code_new: exchange.status_code,
      response_diff: response_diff(body),
      headers_diff: headers,
      diff_summary: summary(body, headers),
      skipped_comparison: if(body == :not_compared, do: :content_type_mismatch)
    }
  end

  # One `content-type` entry when the family moved, with the values as
  # they are: the review shows what it moved to.
  defp content_type_change(view, exchange),
    do: %{
      "content-type" => %{
        change: "changed",
        old: view.response_content_type,
        new: exchange.response_content_type
      }
    }

  defp headers_presence([], _old, _new), do: %{}

  defp headers_presence(watched, old, new) do
    old = by_lower_name(old)
    new = by_lower_name(new)

    for name <- watched,
        change = presence_change(Map.get(old, name), Map.get(new, name)),
        into: %{},
        do: {name, change}
  end

  defp presence_change(nil, nil), do: nil
  defp presence_change(nil, value), do: %{change: "added", value: value}
  defp presence_change(value, nil), do: %{change: "removed", value: value}
  defp presence_change(_old, _new), do: nil

  defp by_lower_name(headers) when is_map(headers),
    do: Map.new(headers, fn {name, value} -> {String.downcase(to_string(name)), value} end)

  defp by_lower_name(_none), do: %{}

  # The key paths one JSON body has and the other lacks; nothing for a
  # body that is not JSON on both sides, or does not decode.
  defp body_change(view, exchange, rules) do
    with true <- json?(view.response_content_type) and json?(exchange.response_content_type),
         {:ok, old} <- decode(ResponseDiffer.response_body(view), "stub #{view.id}"),
         {:ok, new} <- decode(ResponseDiffer.response_body(exchange), "exchange #{exchange.id}") do
      %{added: added, removed: removed} = BodyPaths.structure_change(old, new)
      kept = &Enum.reject(&1, fn path -> IgnoreRuleMatcher.body_path_ignored?(path, rules) end)
      %{added: kept.(added), removed: kept.(removed)}
    else
      _not_json -> :not_json
    end
  end

  defp json?(content_type), do: Comparability.body_kind(content_type) == :json

  # A JSON body that does not decode is not compared, and says so.
  defp decode(body, what) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, _json} = ok ->
        ok

      {:error, error} ->
        Logger.warning(
          "[StubDiff] The JSON body of #{what} does not decode; its structure is not compared: " <>
            Exception.message(error)
        )

        :error
    end
  end

  defp decode(_none, _what), do: :error

  defp response_diff(%{added: added, removed: removed}) when added != [] or removed != [],
    do:
      Enum.map_join(added, "\n", &("+ " <> &1))
      |> join_lines(Enum.map_join(removed, "\n", &("- " <> &1)))

  defp response_diff(_unchanged), do: nil

  defp join_lines("", second), do: second
  defp join_lines(first, ""), do: first
  defp join_lines(first, second), do: first <> "\n" <> second

  defp summary(%{added: added, removed: removed}, headers) do
    %{
      "comparison" => @comparison,
      "content_type" => "json",
      "paths_added" => added,
      "paths_removed" => removed,
      "fields_added" => length(added),
      "fields_removed" => length(removed),
      "fields_changed" => 0,
      "array_items_added" => 0,
      "array_items_removed" => 0,
      "total_changes" => length(added) + length(removed),
      "headers" => headers |> Map.keys() |> Enum.sort()
    }
  end

  defp summary(not_compared, headers) do
    %{
      "comparison" => @comparison,
      "body" => to_string(not_compared),
      "headers" => headers |> Map.keys() |> Enum.sort()
    }
  end
end
