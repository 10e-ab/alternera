defmodule Alternera.DataMasker do
  @moduledoc """
  Utilities for masking data in headers, query parameters, and request/response bodies based on user settings.

  Every masking function takes a `t:scope/0` where it used to take a tenant
  id: the tenant whose mask lists apply, or `:unmasked` for a viewer who may
  see the recorded values (`Alternera.MaskingAccess.scope/2` decides).
  Under `:unmasked` the data comes back as it is stored.

  `{:tokens, tenant_id}` masks what the tenant's scope masks, each value as
  its token (`Alternera.MaskToken`) in place of `**********`: the scope
  a pipeline test is shown under, where a viewer must tell two hidden values
  apart (`tokenized/2`).
  """

  require Logger

  alias Alternera.BodyPatterns
  alias Alternera.BodyStorage
  alias Alternera.MaskToken
  alias Alternera.Settings
  alias Alternera.Settings.Defaults

  @mask_value Defaults.mask_value()

  @typedoc "The tenant whose masking applies, or `:unmasked` for none."
  @type scope :: Ash.UUID.t() | String.t() | nil | :unmasked | {:tokens, String.t() | nil}

  @doc """
  `scope` with its masked values shown as tokens: `{:tokens, tenant_id}`,
  or `:unmasked` as it is.
  """
  @spec tokenized(scope(), String.t() | nil) :: scope()
  def tokenized(:unmasked, _tenant_id), do: :unmasked
  def tokenized({:tokens, _tenant} = scope, _tenant_id), do: scope
  def tokenized(_scope, tenant_id), do: {:tokens, tenant_id}

  @doc """
  Mask headers based on current settings.

  ## Examples

      iex> headers = %{"authorization" => "Bearer token123", "user-agent" => "Chrome"}
      iex> Alternera.DataMasker.mask_headers(headers)
      %{"authorization" => "**********", "user-agent" => "Chrome"}
  """
  def mask_headers(headers, tenant_id \\ nil)

  def mask_headers(headers, :unmasked), do: headers

  def mask_headers(headers, {:tokens, tenant_id}) when is_map(headers),
    do: mask_map_values(headers, Settings.get_mask_headers(tenant_id), token_fun(tenant_id))

  def mask_headers(headers, tenant_id) when is_map(headers) do
    mask_headers_list = Settings.get_mask_headers(tenant_id)
    mask_map_values(headers, mask_headers_list)
  end

  def mask_headers(headers, _tenant_id), do: headers

  @doc """
  Mask query parameters based on current settings.

  ## Examples

      iex> query_params = %{"token" => "abc123", "search" => "elixir"}
      iex> Alternera.DataMasker.mask_query_params(query_params)
      %{"token" => "**********", "search" => "elixir"}
  """
  def mask_query_params(query_params, tenant_id \\ nil)

  def mask_query_params(query_params, :unmasked), do: query_params

  def mask_query_params(query_params, {:tokens, tenant_id}) when is_map(query_params) do
    mask_map_values(
      query_params,
      Settings.get_mask_query_params(tenant_id),
      token_fun(tenant_id)
    )
  end

  def mask_query_params(query_params, tenant_id) when is_map(query_params) do
    mask_query_params_list = Settings.get_mask_query_params(tenant_id)
    mask_map_values(query_params, mask_query_params_list)
  end

  def mask_query_params(query_params, _tenant_id), do: query_params

  # Private helper functions

  defp token_fun(tenant_id), do: &token_of(tenant_id, &1)

  defp token_of(tenant_id, value) when is_binary(value), do: MaskToken.token(tenant_id, value)
  defp token_of(_tenant_id, _value), do: @mask_value

  defp mask_map_values(data_map, mask_keys, replace \\ fn _value -> @mask_value end)

  defp mask_map_values(data_map, mask_keys, replace)
       when is_map(data_map) and is_list(mask_keys) do
    # Normalize mask keys to lowercase for case-insensitive comparison
    normalized_mask_keys = Enum.map(mask_keys, &String.downcase/1)

    Enum.reduce(data_map, %{}, fn {key, value}, acc ->
      key_str = to_string(key)
      normalized_key = String.downcase(key_str)

      masked_value =
        if normalized_key in normalized_mask_keys do
          replace.(value)
        else
          value
        end

      Map.put(acc, key, masked_value)
    end)
  end

  defp mask_map_values(data_map, _mask_keys, _replace), do: data_map

  @doc """
  Mask data in request/response bodies based on regex patterns.

  ## Examples

      iex> body = "grant_type=client_credentials&client_secret=abc123&scope=read"
      iex> Alternera.DataMasker.mask_body(body)
      "grant_type=client_credentials&client_secret=**********&scope=read"
  """
  def mask_body(body, tenant_id \\ nil)

  def mask_body(body, {:tokens, tenant_id}) when is_binary(body) do
    BodyPatterns.substitute(
      body,
      body_patterns(tenant_id),
      token_fun(tenant_id),
      "[DataMasker] Mask regex failed to compile; body shown UNMASKED."
    )
  end

  def mask_body(body, tenant_id) when is_binary(body) do
    mask_body_with_patterns(body, body_patterns(tenant_id))
  end

  def mask_body(body, _tenant_id), do: body

  @doc """
  The body patterns that apply under `scope`: the tenant's
  `mask_body_patterns`, or none for `:unmasked`.
  """
  @spec body_patterns(scope()) :: [String.t()]
  def body_patterns(:unmasked), do: []
  def body_patterns({:tokens, tenant_id}), do: body_patterns(tenant_id)
  def body_patterns(tenant_id), do: Settings.get_mask_body_patterns(tenant_id)

  @doc """
  Mask data in body content using specific regex patterns, replacing with empty strings for search.
  This prevents searching on sensitive values by removing them entirely from search text.
  """
  def mask_body_with_empty_strings(body, patterns) when is_binary(body) and is_list(patterns) do
    # SECURITY: a bad mask pattern means the value stays searchable.
    BodyPatterns.substitute(
      body,
      patterns,
      "",
      "[DataMasker] Mask regex failed to compile; body left unmasked for search."
    )
  end

  def mask_body_with_empty_strings(body, _patterns), do: body

  @doc """
  Mask data in body content using specific regex patterns.
  This is useful when you want to use custom patterns instead of the global ones.

  ## Examples

      iex> body = "{\\"password\\": \\"secret123\\", \\"username\\": \\"john\\"}"
      iex> patterns = ["\\"password\\":\\s*\\"[^\\"]*\\""]
      iex> Alternera.DataMasker.mask_body_with_patterns(body, patterns)
      "{\\"password\\": \\"**********\\", \\"username\\": \\"john\\"}"
  """
  def mask_body_with_patterns(body, patterns) when is_binary(body) and is_list(patterns) do
    # SECURITY: a bad mask pattern means the body is shown UNMASKED for that
    # pattern; the engine logs it so operators can fix the pattern.
    BodyPatterns.substitute(
      body,
      patterns,
      @mask_value,
      "[DataMasker] Mask regex failed to compile; body shown UNMASKED."
    )
  end

  def mask_body_with_patterns(body, _patterns), do: body

  @doc """
  Check if a given body content contains data that should be masked based on current patterns.
  """
  def body_contains_masked_data?(body) when is_binary(body) do
    mask_patterns = Settings.get_mask_body_patterns()
    body_contains_masked_data_with_patterns?(body, mask_patterns)
  end

  def body_contains_masked_data?(_body), do: false

  @doc """
  Check if a given body content contains data that should be masked based on specific patterns.
  """
  def body_contains_masked_data_with_patterns?(body, patterns)
      when is_binary(body) and is_list(patterns) do
    BodyPatterns.any_match?(
      body,
      patterns,
      "[DataMasker] Mask regex failed to compile; contains-masked-data check skipped."
    )
  end

  def body_contains_masked_data_with_patterns?(_body, _patterns), do: false

  @doc """
  Get the mask value used for masked data.
  """
  def mask_value, do: @mask_value

  # Common patterns for sensitive header/query param names.
  # These are checked case-insensitively.
  @sensitive_patterns [
    "secret",
    "password",
    "passwd",
    "token",
    "api_key",
    "apikey",
    "api-key",
    "auth",
    "authorization",
    "bearer",
    "credential",
    "private",
    "access_key",
    "accesskey",
    "session",
    "cookie",
    "jwt",
    "x-api-key",
    "x-auth",
    "x-token",
    "client_secret",
    "client-secret"
  ]

  @doc """
  Check if a header or query param key name is considered sensitive.
  A key is sensitive if:
  1. It matches any pattern in the configured mask_headers/mask_query_params list, OR
  2. It contains any common sensitive pattern (secret, password, token, etc.)

  ## Examples

      iex> Alternera.DataMasker.sensitive_key?("client-secret")
      true
      iex> Alternera.DataMasker.sensitive_key?("Authorization")
      true
      iex> Alternera.DataMasker.sensitive_key?("Content-Type")
      false
  """
  def sensitive_key?(key, tenant_id \\ nil)

  def sensitive_key?(key, tenant_id) when is_binary(key) do
    normalized_key = String.downcase(key)

    # First check built-in sensitive patterns (always checked)
    matches_pattern =
      Enum.any?(@sensitive_patterns, fn pattern ->
        String.contains?(normalized_key, pattern)
      end)

    if matches_pattern do
      true
    else
      # Only check configured mask lists if we have a valid tenant_id. The
      # downcased union of both lists is derived once at cache-build time —
      # this runs per rendered header/param key.
      if tenant_id do
        tenant_id
        |> Settings.get_configured_mask_keys()
        |> MapSet.member?(normalized_key)
      else
        false
      end
    end
  end

  def sensitive_key?(_, _), do: false

  @doc """
  Check if a specific header key should be masked (either configured or matches patterns).
  """
  def header_should_mask?(header_name, tenant_id \\ nil) do
    sensitive_key?(header_name, tenant_id)
  end

  @doc """
  Check if a specific query param key should be masked (either configured or matches patterns).
  """
  def query_param_should_mask?(param_name, tenant_id \\ nil) do
    sensitive_key?(param_name, tenant_id)
  end

  @doc """
  Whether a header / query-param key should be masked in the UI based on the
  TENANT'S configured mask list only (case-insensitive) — the built-in
  always-on sensitive-key patterns are intentionally NOT applied. `masking_enabled`
  gates whether the configured list applies at all.

  Shared by the exchange/search views (`HttpExchangeComponents`) and the replay
  modal so the display-masking rule lives in one place.

  ## Examples

      iex> Alternera.DataMasker.config_masked_key?("Cookie", true, ["cookie"])
      true
      iex> Alternera.DataMasker.config_masked_key?("Cookie", false, ["cookie"])
      false
      iex> Alternera.DataMasker.config_masked_key?("Accept", true, ["cookie"])
      false
  """
  def config_masked_key?(key, masking_enabled, mask_list)

  def config_masked_key?(key, true, mask_list) when is_binary(key) and is_list(mask_list) do
    downcased = String.downcase(key)
    Enum.any?(mask_list, fn m -> String.downcase(to_string(m)) == downcased end)
  end

  def config_masked_key?(_key, _masking_enabled, _mask_list), do: false

  @doc """
  Mask a single value if the key is sensitive.
  Returns the masked value or original value.
  """
  def maybe_mask_value(key, value, tenant_id \\ nil) do
    if sensitive_key?(key, tenant_id) do
      @mask_value
    else
      value
    end
  end

  @doc """
  `url` with the value of every query param the tenant masks replaced by
  the mask token — the form MCP returns a URL in. (The screen shows no
  query string at all.) Names are compared percent-decoded and
  case-insensitively, as `mask_query_params/2` compares the decoded map;
  parameter order, the rest of the encoding and any `#fragment` are kept.

  ## Examples

      iex> Alternera.DataMasker.mask_url_query("https://a.test/p?q=1", nil)
      "https://a.test/p?q=1"
  """
  def mask_url_query(url, :unmasked), do: url

  def mask_url_query(url, {:tokens, tenant_id}) when is_binary(url) do
    replace_query_values(url, Settings.get_mask_query_params(tenant_id), token_fun(tenant_id))
  end

  def mask_url_query(url, tenant_id) when is_binary(url) do
    replace_query_values(url, Settings.get_mask_query_params(tenant_id), @mask_value)
  end

  def mask_url_query(url, _tenant_id), do: url

  @doc """
  `url` with the value of every query param in `names` replaced by
  `replacement`, by the rule `mask_url_query/2` applies: names compared
  percent-decoded and case-insensitively, order, the rest of the encoding
  and any `#fragment` kept. `Alternera.DataRedactor.redact_url_query/2`
  shares it.
  """
  @spec replace_query_values(term(), [String.t()], String.t() | (String.t() -> String.t())) ::
          term()
  def replace_query_values(url, [_ | _] = names, replacement) when is_binary(url),
    do: replace_url_query_with(url, MapSet.new(names, &String.downcase/1), replacement)

  def replace_query_values(url, _names, _replacement), do: url

  @doc """
  What a viewer is shown of a header map that a recording stores: redacted
  as the tenant's recording redacts it (`Alternera.DataRedactor`, by
  `tenant_id`), then masked under `scope`.

  For a value read from storage the redaction changes nothing (it was
  redacted on the way in); it matters for a value the proxy computed and
  did not store, such as the request after a pipeline in the editor's
  preview, so that it is shown as the recording would have kept it. The
  redaction applies whatever the scope: an `:unmasked` viewer never sees a
  value the tenant redacts.
  """
  @spec shown_headers(term(), String.t() | nil, scope()) :: term()
  def shown_headers(headers, tenant_id, scope) when is_map(headers) do
    headers
    |> Alternera.DataRedactor.redact_headers(tenant_id)
    |> mask_headers(scope)
  end

  def shown_headers(headers, _tenant_id, _scope), do: headers

  @doc "A query-param map as `shown_headers/3` shows headers."
  @spec shown_query_params(term(), String.t() | nil, scope()) :: term()
  def shown_query_params(params, tenant_id, scope) when is_map(params) do
    params
    |> Alternera.DataRedactor.redact_query_params(tenant_id)
    |> mask_query_params(scope)
  end

  def shown_query_params(params, _tenant_id, _scope), do: params

  @doc """
  A URL as `shown_headers/3` shows headers: the values of the query params
  the tenant redacts, then of those it masks, replaced in place.
  """
  @spec shown_url(term(), String.t() | nil, scope()) :: term()
  def shown_url(url, tenant_id, scope) when is_binary(url) do
    url
    |> Alternera.DataRedactor.redact_url_query(tenant_id)
    |> mask_url_query(scope)
  end

  def shown_url(url, _tenant_id, _scope), do: url

  @doc """
  A body as `shown_headers/3` shows headers, by the tenant's body patterns.
  Bytes that are not UTF-8 are not text a pattern applies to and come back
  as they are, as anything that is not a binary does.
  """
  @spec shown_body(term(), String.t() | nil, scope()) :: term()
  def shown_body(body, tenant_id, scope) when is_binary(body) do
    if String.valid?(body) do
      body
      |> Alternera.DataRedactor.redact_body(tenant_id)
      |> mask_body(scope)
    else
      body
    end
  end

  def shown_body(body, _tenant_id, _scope), do: body

  @doc """
  The keys present in both maps whose values differ, as given: what a
  before/after view needs to keep a change visible once both sides are
  shown masked (`shown_headers/3`), where a changed value and the one it
  replaced both read as the mask token.

  ## Examples

      iex> Alternera.DataMasker.changed_keys(%{"a" => "1", "b" => "2", "c" => "3"}, %{"a" => "1", "b" => "x", "d" => "4"})
      ["b"]
  """
  @spec changed_keys(term(), term()) :: [term()]
  def changed_keys(before, after_map) when is_map(before) and is_map(after_map) do
    for {key, value} <- before,
        Map.has_key?(after_map, key),
        Map.fetch!(after_map, key) != value,
        do: key
  end

  def changed_keys(_before, _after_map), do: []

  defp replace_url_query_with(url, names, replacement) do
    case :binary.split(url, "?") do
      [base, rest] ->
        {query, fragment} =
          case :binary.split(rest, "#") do
            [query, fragment] -> {query, "#" <> fragment}
            [query] -> {query, ""}
          end

        masked =
          query
          |> String.split("&")
          |> Enum.map_join("&", &replace_query_pair(&1, names, replacement))

        base <> "?" <> masked <> fragment

      [_no_query] ->
        url
    end
  end

  defp replace_query_pair(pair, names, replacement) do
    case :binary.split(pair, "=") do
      [name, value] ->
        if masked_param_name?(name, names),
          do: name <> "=" <> replacement_for(replacement, value),
          else: pair

      [_name_only] ->
        pair
    end
  end

  defp replacement_for(replace, value) when is_function(replace, 1), do: replace.(value)
  defp replacement_for(replacement, _value), do: replacement

  @doc """
  The values `scope` hides in `data`, each as it is stored: what a token
  shown under `{:tokens, tenant_id}` stands for (`MaskToken.dictionary/2`).
  `data` is `{:headers, map}`, `{:query_params, map}`, `{:url, url}` or
  `{:body, text}`; anything else hides nothing. A query value is given as
  the URL holds it, percent-encoded.
  """
  @spec hidden_values({atom(), term()}, scope()) :: [String.t()]
  def hidden_values(_data, :unmasked), do: []
  def hidden_values(data, {:tokens, tenant_id}), do: hidden_values(data, tenant_id)

  def hidden_values({:headers, headers}, tenant_id) when is_map(headers),
    do: hidden_map_values(headers, Settings.get_mask_headers(tenant_id))

  def hidden_values({:query_params, params}, tenant_id) when is_map(params),
    do: hidden_map_values(params, Settings.get_mask_query_params(tenant_id))

  def hidden_values({:url, url}, tenant_id) when is_binary(url) do
    names = MapSet.new(Settings.get_mask_query_params(tenant_id), &String.downcase/1)

    with [_base, rest] <- :binary.split(url, "?"),
         [query | _fragment] <- :binary.split(rest, "#") do
      for pair <- String.split(query, "&"),
          [name, value] <- [:binary.split(pair, "=")],
          masked_param_name?(name, names),
          do: value
    else
      _no_query -> []
    end
  end

  def hidden_values({:body, body}, tenant_id) when is_binary(body) do
    if String.valid?(body),
      do:
        BodyPatterns.matched_values(
          body,
          body_patterns(tenant_id),
          "[DataMasker] Mask regex failed to compile; its values get no token."
        ),
      else: []
  end

  def hidden_values(_data, _tenant_id), do: []

  defp hidden_map_values(map, mask_keys) when is_list(mask_keys) do
    keys = MapSet.new(mask_keys, &String.downcase/1)

    for {key, value} <- map,
        is_binary(value),
        MapSet.member?(keys, String.downcase(to_string(key))),
        do: value
  end

  defp hidden_map_values(_map, _mask_keys), do: []

  defp masked_param_name?(name, names) do
    decoded =
      try do
        URI.decode_www_form(name)
      rescue
        ArgumentError -> name
      end

    MapSet.member?(names, String.downcase(decoded))
  end

  @doc """
  A WebSocket session with its upgrade request's `headers` and
  `query_params` masked for display by the tenant's configured lists, the
  rule the HTTP exchange view applies, and the masked params' values in
  `upstream_url` replaced as `mask_url_query/2` does — the screen shows the
  URL without its query string, but a row's tooltip and the details' copy
  button carry the whole URL. A field that is not a map (not loaded, nil)
  is left alone, and so is a URL that is not a string.
  """
  def mask_session_for_display(%{} = session, tenant_id) do
    session
    |> mask_map_field(:headers, &mask_headers(&1, tenant_id))
    |> mask_map_field(:query_params, &mask_query_params(&1, tenant_id))
    |> mask_upstream_url(tenant_id)
  end

  def mask_session_for_display(session, _tenant_id), do: session

  defp mask_upstream_url(%{upstream_url: url} = session, tenant_id) when is_binary(url),
    do: Map.put(session, :upstream_url, mask_url_query(url, tenant_id))

  defp mask_upstream_url(session, _tenant_id), do: session

  defp mask_map_field(record, key, mask_fun) do
    case Map.get(record, key) do
      %{} = value when not is_struct(value) -> Map.put(record, key, mask_fun.(value))
      _ -> record
    end
  end

  @doc """
  Get displayable body content for UI, handling all storage types.

  A text body is masked by the patterns of `tenant_id` (a `t:scope/0`)
  wherever it is stored: inline, or in a file, where the whole body is masked
  before the preview is cut from it, since a masked span may straddle the
  cut. A binary body is shown as a hex preview of its bytes masked the same
  way: the patterns are byte-mode regexes, and a text body in a legacy
  charset or with one stray byte is stored as binary.

  Accepts an optional body_type to specify which body content to retrieve
  (for HttpExchange records that have both request and response bodies).
  """
  def get_displayable_body_content(record, tenant_id, body_type)

  def get_displayable_body_content(record, tenant_id, body_type) when is_map(record) do
    storage_type = get_storage_type(record, body_type)

    case storage_type do
      :inline_text -> handle_inline_text_body(record, tenant_id, body_type)
      :inline_binary -> handle_inline_binary_body(record, tenant_id, body_type)
      :file -> handle_file_body(record, tenant_id, body_type)
      _ -> {:ok, :empty, ""}
    end
  rescue
    error ->
      # Only what identifies the record: the record itself holds the stored
      # headers and bodies, unmasked, and the exception's message may quote
      # them, so neither goes to the log.
      Logger.error(
        "Error displaying body content: #{inspect(error.__struct__)}, " <>
          "record id=#{inspect(Map.get(record, :id))} " <>
          "tenant=#{inspect(Map.get(record, :tenant_id))} body_type=#{inspect(body_type)}\n" <>
          format_stacktrace_without_args(__STACKTRACE__)
      )

      {:error, :display_error}
  end

  def get_displayable_body_content(_, _, _), do: {:ok, :empty, ""}

  @doc """
  `get_displayable_body_content/3` with whether the masking changed what is
  shown: `{result, masked?}`. `masked?` is what decides that a body gets a
  control to show the stored form (the monitor's peek button); it is false
  for an empty body, under `:unmasked`, and when the patterns match nothing
  in the part that is shown, text or hex preview. A file-stored body is read once.
  """
  @spec get_displayable_body_content_flagged(term(), scope(), String.t() | nil) ::
          {{:ok, atom(), binary()} | {:error, term()}, boolean()}
  def get_displayable_body_content_flagged(record, scope, body_type) when is_map(record) do
    case get_storage_type(record, body_type) do
      :inline_text ->
        flag_inline_text_body(record, scope, body_type)

      :inline_binary ->
        flag_inline_binary_body(record, scope, body_type)

      :file ->
        flag_file_body(record, scope, body_type)

      _other ->
        {get_displayable_body_content(record, scope, body_type), false}
    end
  rescue
    error ->
      # As in get_displayable_body_content/3: no record, no exception message.
      Logger.error(
        "Error displaying body content: #{inspect(error.__struct__)}, " <>
          "record id=#{inspect(Map.get(record, :id))} " <>
          "tenant=#{inspect(Map.get(record, :tenant_id))} body_type=#{inspect(body_type)}\n" <>
          format_stacktrace_without_args(__STACKTRACE__)
      )

      {{:error, :display_error}, false}
  end

  def get_displayable_body_content_flagged(_, _, _), do: {{:ok, :empty, ""}, false}

  # A stacktrace entry of a BIF carries its arguments, which here are stored
  # values: keep the arity only.
  defp format_stacktrace_without_args(stacktrace) do
    stacktrace
    |> Enum.map(fn
      {mod, fun, args, location} when is_list(args) -> {mod, fun, length(args), location}
      entry -> entry
    end)
    |> Exception.format_stacktrace()
  end

  defp flag_inline_text_body(record, scope, body_type) do
    case Map.get(record, body_type_field(body_type, :text_body)) do
      text when is_binary(text) ->
        masked = mask_body(text, scope)
        {{:ok, :text, masked}, masked != text}

      _none ->
        {{:ok, :empty, ""}, false}
    end
  end

  defp flag_inline_binary_body(record, scope, body_type) do
    case inline_binary_body(record, body_type) do
      {:text, text} ->
        masked = mask_body(text, scope)
        {{:ok, :text, masked}, masked != text}

      {:binary, body, content_type} ->
        shown = binary_preview(body, content_type, scope)
        {{:ok, :binary, shown}, shown != BodyStorage.create_preview(body, content_type)}

      :empty ->
        {{:ok, :empty, ""}, false}
    end
  end

  defp flag_file_body(record, scope, body_type) do
    path = Map.get(record, body_type_field(body_type, :file_path))
    content_type = get_content_type(record, body_type)

    with true <- is_binary(path),
         {:ok, content} <- BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
      if BodyStorage.is_binary_content?(content, content_type) do
        shown = binary_preview(content, content_type, scope)
        {{:ok, :binary, shown}, shown != BodyStorage.create_preview(content, content_type)}
      else
        shown = content |> mask_body(scope) |> BodyStorage.create_preview(content_type)
        {{:ok, :text, shown}, shown != BodyStorage.create_preview(content, content_type)}
      end
    else
      false -> {{:ok, :empty, ""}, false}
      # retrieve_body/1 has logged the reason
      {:error, reason} -> {{:error, reason}, false}
    end
  end

  defp get_storage_type(record, body_type) do
    field = body_type_field(body_type, :storage_type)

    case Map.get(record, field) do
      value when is_binary(value) -> String.to_existing_atom(value)
      value when is_atom(value) -> value
      _ -> nil
    end
  end

  # "probe" is an alias for "request" body type (used in UI components)
  defp body_type_field("request", :storage_type), do: :request_storage_type
  defp body_type_field("probe", :storage_type), do: :request_storage_type
  defp body_type_field(_, :storage_type), do: :response_storage_type
  defp body_type_field("request", :text_body), do: :request_text_body
  defp body_type_field("probe", :text_body), do: :request_text_body
  defp body_type_field(_, :text_body), do: :response_text_body
  defp body_type_field("request", :binary_body), do: :request_binary_body
  defp body_type_field("probe", :binary_body), do: :request_binary_body
  defp body_type_field(_, :binary_body), do: :response_binary_body
  defp body_type_field("request", :content_type), do: :request_content_type
  defp body_type_field("probe", :content_type), do: :request_content_type
  defp body_type_field("response", :content_type), do: :response_content_type
  defp body_type_field(_, :content_type), do: :content_type
  defp body_type_field("request", :file_path), do: :request_body_file_path
  defp body_type_field("probe", :file_path), do: :request_body_file_path
  defp body_type_field("response", :file_path), do: :response_body_file_path
  defp body_type_field(_, :file_path), do: :body_file_path

  defp handle_inline_text_body(record, tenant_id, body_type) do
    field = body_type_field(body_type, :text_body)
    text_body = Map.get(record, field)

    if is_binary(text_body) do
      {:ok, :text, mask_body(text_body, tenant_id)}
    else
      {:ok, :empty, ""}
    end
  end

  defp handle_inline_binary_body(record, tenant_id, body_type) do
    case inline_binary_body(record, body_type) do
      {:text, text} ->
        {:ok, :text, mask_body(text, tenant_id)}

      {:binary, body, content_type} ->
        {:ok, :binary, binary_preview(body, content_type, tenant_id)}

      :empty ->
        {:ok, :empty, ""}
    end
  end

  # A body in the binary column: `{:text, body}` when its content type is
  # one `BodyStorage` now reads as text and the bytes are clean UTF-8 (a row
  # recorded before the type was known as text, such as
  # `application/x-amz-json-1.0`), so it is masked and shown like any text
  # body; otherwise `{:binary, body, content_type}`, shown as a hex preview
  # (`binary_preview/3`).
  defp inline_binary_body(record, body_type) do
    case Map.get(record, body_type_field(body_type, :binary_body)) do
      body when is_binary(body) ->
        content_type = get_content_type(record, body_type)

        if String.valid?(body) and not String.contains?(body, <<0>>) and
             not BodyStorage.is_binary_content?(body, content_type) do
          {:text, body}
        else
          {:binary, body, content_type}
        end

      _none ->
        :empty
    end
  end

  # The hex preview of a body that is not shown as text, masked first. The
  # preview's ASCII column prints the body's printable bytes, and a body in a
  # legacy charset (Latin-1 form fields) or with one stray byte is stored as
  # binary, yet the patterns, byte-mode regexes, match it as they would text.
  # Masked whole, then cut: a match may straddle the preview's end.
  defp binary_preview(body, content_type, scope) do
    body |> mask_body(scope) |> BodyStorage.create_preview(content_type)
  end

  defp handle_file_body(record, tenant_id, body_type) do
    field = body_type_field(body_type, :file_path)
    body_file_path = Map.get(record, field)

    if is_binary(body_file_path) do
      retrieve_and_preview_file(body_file_path, record, tenant_id, body_type)
    else
      {:ok, :empty, ""}
    end
  end

  defp retrieve_and_preview_file(body_file_path, record, tenant_id, body_type) do
    case Alternera.BodyStorage.retrieve_body(%{
           storage_type: :file,
           file_path: body_file_path
         }) do
      {:ok, content} ->
        content_type = get_content_type(record, body_type)

        if Alternera.BodyStorage.is_binary_content?(content, content_type) do
          {:ok, :binary, binary_preview(content, content_type, tenant_id)}
        else
          # Masked whole, then cut: a span the patterns match may straddle
          # the preview's end.
          masked = mask_body(content, tenant_id)
          {:ok, :text, Alternera.BodyStorage.create_preview(masked, content_type)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_content_type(record, body_type) do
    field = body_type_field(body_type, :content_type)
    Map.get(record, field, "application/octet-stream")
  end

  @doc """
  Get body content for search filtering with the new storage structure.
  For performance, file-stored bodies are limited to first 64KB for search.
  """
  def get_body_for_search(record, tenant_id \\ nil)

  def get_body_for_search(record, tenant_id) when is_map(record) do
    settings = Settings.get_settings(tenant_id)
    unrestricted? = Settings.get_effective_allow_filter_on_masked_data(tenant_id)

    case record.storage_type do
      :inline_text when is_binary(record.text_body) ->
        if unrestricted? do
          record.text_body
        else
          mask_body_with_empty_strings(record.text_body, settings.mask_body_patterns)
        end

      :file when is_binary(record.body_file_path) ->
        # For file-stored bodies, read first 64KB for search to balance performance vs searchability
        case get_file_content_for_search(record.body_file_path, record.content_type) do
          {:ok, content} ->
            if unrestricted? do
              content
            else
              mask_body_with_empty_strings(content, settings.mask_body_patterns)
            end

          {:error, _} ->
            # If file can't be read, exclude from search
            ""
        end

      _ ->
        # Don't include binary bodies in search for performance
        ""
    end
  end

  def get_body_for_search(_, _), do: ""

  # Read a portion of file content for search purposes.
  # Only reads first 64KB and only if content appears to be text.
  @spec get_file_content_for_search(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  defp get_file_content_for_search(file_path, content_type) do
    cond do
      # Body file paths reach this from record columns, and on Testing.Test
      # those columns are writable over the API. Every other reader goes
      # through BodyStorage, which enforces this; keep the invariant here too
      # so wiring this up later cannot reintroduce an arbitrary file read.
      not BodyStorage.within_storage_root?(file_path) ->
        Logger.error("Refusing to search body file outside storage root: #{file_path}")
        {:error, :path_outside_storage_root}

      not text_content_type?(content_type) ->
        # Don't search binary content
        {:error, :binary_content}

      true ->
        read_file_head_for_search(file_path)
    end
  end

  defp read_file_head_for_search(file_path) do
    # Read first 64KB for search performance
    search_limit = 64 * 1024

    case File.open(file_path, [:read, :binary]) do
      {:ok, file} ->
        try do
          case IO.binread(file, search_limit) do
            :eof -> {:ok, ""}
            {:error, reason} -> {:error, reason}
            content when is_binary(content) -> {:ok, content}
          end
        after
          File.close(file)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Check if content type represents text content
  defp text_content_type?(content_type) when is_binary(content_type) do
    content_type = String.downcase(content_type)

    Enum.any?(
      [
        "text/",
        "application/json",
        "application/xml",
        "application/javascript",
        "application/x-www-form-urlencoded"
      ],
      &String.contains?(content_type, &1)
    )
  end

  defp text_content_type?(_), do: false
end
