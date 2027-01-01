defmodule Alternera.DataRedactor do
  @moduledoc """
  Utilities for permanently redacting sensitive data from headers, query parameters,
  and request/response bodies before storage in the database.

  Unlike DataMasker which only hides data in the UI, DataRedactor permanently
  removes sensitive data before it's stored.

  Every entry point takes the `scope` of what to redact: a tenant id (the
  tenant's lists, when its redaction is on) or a `DataRedactor.Scope`,
  which adds what an exchange's Configuration steps name, whether the
  tenant's redaction is on or not (`scope/2`). A body is redacted by side
  (`redact_body/3`); a caller that does not know the side gets both sides'
  patterns (`redact_body/2`), never fewer.
  """

  alias Alternera.BodyPatterns
  alias Alternera.DataRedactor.Scope
  alias Alternera.DraftTokenText
  alias Alternera.HeaderUtils
  alias Alternera.Settings
  alias Alternera.SettingsCache

  @redacted_value "[REDACTED]"

  @invalid_pattern_warning "[DataRedactor] Redaction regex failed to compile; " <>
                             "body stored UNREDACTED."

  @typedoc "What to redact: a tenant id (its settings alone) or an exchange's scope."
  @type scope :: String.t() | nil | Scope.t()

  @doc """
  The redaction scope of one exchange: `tenant_id`'s lists when its
  redaction is on, plus the lists in `directives` (the exchange's merged
  Configuration directives), which apply either way.
  """
  @spec scope(String.t() | nil, map()) :: Scope.t()
  def scope(tenant_id, directives) when is_map(directives), do: Scope.build(tenant_id, directives)

  @doc "A scope as it is, or the tenant-only scope of a tenant id."
  @spec scope(scope()) :: Scope.t()
  def scope(%Scope{} = scope), do: scope
  def scope(tenant_id), do: Scope.build(tenant_id, %{})

  @doc """
  Get the current redaction settings from cache.
  Returns empty lists if no settings are configured.
  Accepts an optional tenant_id for multi-tenant support.
  """
  def get_settings(tenant_id \\ nil) do
    Settings.get_settings(tenant_id)
  end

  @doc """
  Check if redaction is enabled.
  """
  def redaction_enabled?(tenant_id \\ nil) do
    SettingsCache.get_setting(tenant_id, :redaction_enabled, nil) || false
  end

  @doc """
  Redact headers based on current settings.
  This permanently replaces sensitive header values with [REDACTED].

  ## Examples

      iex> headers = %{"authorization" => "Bearer token123", "user-agent" => "Chrome"}
      iex> Alternera.DataRedactor.redact_headers(headers)
      %{"authorization" => "[REDACTED]", "user-agent" => "Chrome"}
  """
  def redact_headers(headers, tenant_id \\ nil)

  def redact_headers(headers, _scope) when headers == %{}, do: headers

  def redact_headers(headers, scope) when is_map(headers) do
    # The assistant's own model call keeps its key out of the recording,
    # whatever the tenant's lists say (`Alternera.AssistantTraffic`).
    # So does a draft token, wherever a client put it (`Proxy.DraftCall`).
    headers = headers |> Alternera.AssistantTraffic.redact() |> mask_draft_tokens()

    case scope(scope) do
      %Scope{headers: [], query_params: []} ->
        headers

      %Scope{headers: []} = scope ->
        redact_referer(headers, scope)

      %Scope{headers: names} = scope ->
        headers |> redact_map_values(names) |> redact_referer(scope)
    end
  end

  def redact_headers(headers, _tenant_id), do: headers

  defp mask_draft_tokens(map),
    do: Map.new(map, fn {k, value} -> {k, DraftTokenText.mask(value)} end)

  # A `Referer` is a URL: the query params redacted in the request's own
  # URL are redacted in it too. A probe's response headers are a list of
  # values each (`ProbeExecutor.group_headers/1`); a live exchange's is one.
  defp redact_referer(headers, scope) do
    Map.new(headers, fn {key, value} ->
      if HeaderUtils.lower?(to_string(key), "referer"),
        do: {key, redact_referer_value(value, scope)},
        else: {key, value}
    end)
  end

  defp redact_referer_value(value, scope) when is_binary(value),
    do: redact_url_query(value, scope)

  defp redact_referer_value(values, scope) when is_list(values),
    do: Enum.map(values, &redact_url_query(&1, scope))

  defp redact_referer_value(value, _scope), do: value

  @doc """
  Redact query parameters based on current settings.
  This permanently replaces sensitive query parameter values with [REDACTED].

  ## Examples

      iex> query_params = %{"token" => "abc123", "search" => "elixir"}
      iex> Alternera.DataRedactor.redact_query_params(query_params)
      %{"token" => "[REDACTED]", "search" => "elixir"}
  """
  def redact_query_params(query_params, tenant_id \\ nil)

  def redact_query_params(query_params, scope) when is_map(query_params) do
    query_params = mask_draft_tokens(query_params)

    case scope(scope) do
      %Scope{query_params: []} -> query_params
      %Scope{query_params: names} -> redact_map_values(query_params, names)
    end
  end

  def redact_query_params(query_params, _tenant_id), do: query_params

  @doc """
  `url` with the value of every query param the tenant redacts replaced by
  the redaction marker, by the rule `Alternera.DataMasker.mask_url_query/2`
  masks one (`DataMasker.replace_query_values/3`).

  ## Examples

      iex> Alternera.DataRedactor.redact_url_query("https://a.test/p?q=1", nil)
      "https://a.test/p?q=1"
  """
  @spec redact_url_query(term(), scope()) :: term()
  def redact_url_query(url, scope) when is_binary(url) do
    url = DraftTokenText.mask(url)

    case scope(scope) do
      %Scope{query_params: []} ->
        url

      %Scope{query_params: names} ->
        Alternera.DataMasker.replace_query_values(url, names, @redacted_value)
    end
  end

  def redact_url_query(url, _tenant_id), do: url

  @doc """
  `term` with the query of every URL in it redacted (`redact_url_query/2`):
  each binary value under a `:url` or `"url"` key, at any depth of maps
  and lists. For the summaries steps record, such as a Request step's
  `calls`, which name the URLs they called.

  ## Examples

      iex> Alternera.DataRedactor.redact_url_queries(%{calls: [%{url: "https://a.test/p?q=1"}]}, nil)
      %{calls: [%{url: "https://a.test/p?q=1"}]}
  """
  @spec redact_url_queries(term(), scope()) :: term()
  def redact_url_queries(term, scope) do
    scope = scope(scope)
    map_urls(term, &redact_url_query(&1, scope))
  end

  @doc """
  `term` with `fun` applied to every binary value under a `:url` or
  `"url"` key, at any depth of maps and lists (structs are left alone).
  """
  @spec map_urls(term(), (String.t() -> String.t())) :: term()
  def map_urls(%_{} = struct, _fun), do: struct

  def map_urls(%{} = map, fun) do
    Map.new(map, fn
      {key, url} when key in [:url, "url"] and is_binary(url) -> {key, fun.(url)}
      {key, value} -> {key, map_urls(value, fun)}
    end)
  end

  def map_urls(list, fun) when is_list(list), do: Enum.map(list, &map_urls(&1, fun))
  def map_urls(value, _fun), do: value

  @doc """
  Redact data in request/response bodies based on regex patterns.
  This permanently replaces sensitive data with [REDACTED].

  ## Examples

      iex> body = "grant_type=client_credentials&client_secret=abc123&scope=read"
      iex> Alternera.DataRedactor.redact_body(body)
      "grant_type=client_credentials&client_secret=[REDACTED]&scope=read"
  """
  def redact_body(body, scope \\ nil), do: redact_body(body, scope, :both)

  @doc """
  Redact a request or response body with the patterns of that side of
  `scope` (`:both` for a body whose side is not known).
  """
  @spec redact_body(term(), scope(), :request | :response | :both) :: term()
  def redact_body(body, scope, side) when is_binary(body) do
    case Scope.body_patterns(scope(scope), side) do
      [] -> body
      patterns -> redact_body_with_patterns(body, patterns)
    end
  end

  def redact_body(body, _scope, _side), do: body

  @doc """
  The first `keep` bytes of `window` redacted as `redact_body/3` redacts a
  body. `window` holds more of the body than is kept, so that a pattern sees
  past the cut: a match the cut splits is replaced whole, and what is kept
  then ends with it. Nothing after the cut is kept in clear, however much
  shorter redaction makes the rest. A match that ends past `window` is not
  seen when its pattern needs what comes last in it (a closing quote).
  """
  @spec redact_prefix(binary(), non_neg_integer(), scope(), :request | :response | :both) ::
          binary()
  def redact_prefix(window, keep, scope, side) when byte_size(window) <= keep,
    do: redact_body(window, scope, side)

  def redact_prefix(window, keep, scope, side) do
    regexes =
      scope
      |> scope()
      |> Scope.body_patterns(side)
      |> BodyPatterns.compile_all(@invalid_pattern_warning)

    # Twice the match limit for a window twice as long as what is kept, so
    # that a pattern that can read the kept part alone can read the window.
    case BodyPatterns.spans(window, regexes, 2) do
      {:ok, spans} ->
        spans = Enum.filter(spans, fn {start, _length} -> start < keep end)

        cut =
          Enum.reduce(spans, keep, fn {start, length}, cut -> max(cut, start + length) end)

        # The spans may overlap; past `keep`, all the way to `cut` is a match.
        window |> binary_part(0, cut) |> BodyPatterns.replace_spans(spans, @redacted_value)

      {:error, :match_limit} ->
        @redacted_value
    end
  end

  @doc """
  The marker a redacted value is replaced with.

  Public so consumers can recognise an already-redacted value rather than
  hardcoding the string. Mirrors `Alternera.DataMasker.mask_value/0`.
  """
  @spec redacted_value() :: String.t()
  def redacted_value, do: @redacted_value

  @doc """
  Whether `value` is the redaction marker rather than real data.

  Redaction runs once, before storage, so anything derived from a recorded
  exchange can inherit the marker. A consumer building something that would
  SERVE the value — a mock's response headers — must recognise it and drop the
  header at creation: `Set-Cookie: [REDACTED]` is not a cookie, it is a
  placeholder that would be handed to a client.

  A LIST value counts as redacted when every element is the marker. Repeated
  `set-cookie` response headers are folded into a list by the recorder
  (`Streaming.Recording.headers_to_map/1`), and `redact_map_values/2` maps every
  element of a redacted list to the marker — so a response setting two cookies
  under a redacting tenant stores `["[REDACTED]", "[REDACTED]"]`. Matching only
  a one-element list let exactly that case through, on the header this whole
  rule exists for. An empty list is not redacted: it carries no value at all.

  ## Examples

      iex> Alternera.DataRedactor.redacted?("[REDACTED]")
      true
      iex> Alternera.DataRedactor.redacted?("session=abc123")
      false
      iex> Alternera.DataRedactor.redacted?(["[REDACTED]", "[REDACTED]"])
      true
      iex> Alternera.DataRedactor.redacted?(["[REDACTED]", "session=abc123"])
      false
      iex> Alternera.DataRedactor.redacted?([])
      false
  """
  @spec redacted?(term()) :: boolean()
  def redacted?(value) when is_binary(value), do: value == @redacted_value
  def redacted?([_ | _] = values), do: Enum.all?(values, &redacted?/1)
  def redacted?(_), do: false

  @doc """
  Redact headers with specific list of header names.
  Useful for testing or custom redaction logic.
  """
  def redact_headers_with_list(headers, redact_keys)
      when is_map(headers) and is_list(redact_keys) do
    redact_map_values(headers, redact_keys)
  end

  def redact_headers_with_list(headers, _), do: headers

  @doc """
  Redact body with specific list of regex patterns.
  Useful for testing or custom redaction logic.
  """
  def redact_body_with_patterns(body, patterns) when is_binary(body) and is_list(patterns) do
    # SECURITY: a bad redaction pattern means the body is stored UNREDACTED
    # for that pattern; the engine logs it so operators can fix the pattern.
    BodyPatterns.substitute(
      body,
      patterns,
      @redacted_value,
      @invalid_pattern_warning
    )
  end

  def redact_body_with_patterns(body, _patterns), do: body

  # Private helper functions

  defp redact_map_values(data_map, redact_keys) when is_map(data_map) and is_list(redact_keys) do
    # Normalize redact keys to lowercase for case-insensitive comparison
    normalized_redact_keys = Enum.map(redact_keys, &HeaderUtils.lower_value/1)
    # Logger.debug("Normalized redact keys: #{inspect(normalized_redact_keys)}")

    Enum.reduce(data_map, %{}, fn {key, value}, acc ->
      key_str = to_string(key)
      normalized_key = HeaderUtils.lower_value(key_str)

      # Logger.debug(
      #   "Checking key '#{key_str}' (normalized: '#{normalized_key}') against redact list"
      # )

      redacted_value =
        if normalized_key in normalized_redact_keys do
          # Logger.debug("Key '#{key_str}' MATCHES redact list - will redact value")
          # For list values (like Set-Cookie headers), redact each value
          case value do
            values when is_list(values) ->
              Enum.map(values, fn _ -> @redacted_value end)

            _ ->
              @redacted_value
          end
        else
          # Logger.debug("Key '#{key_str}' does not match redact list - keeping original value")
          value
        end

      Map.put(acc, key, redacted_value)
    end)
  end

  defp redact_map_values(data_map, _redact_keys), do: data_map
end
