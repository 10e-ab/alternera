defmodule Alternera.MaskedSearch do
  @moduledoc """
  What a search may match when the tenant hides values on screen.

  Masking is a display filter: the rows hold the real header, query-param
  and body values, and every search filter runs SQL `ILIKE` over the stored
  columns. Left alone, the two disagree in a way that leaks — a viewer who
  sees `authorization: **********` can search headers for `Bearer abc` and
  read the hidden value off the row count, one guess at a time. The tenant
  setting `allow_filter_on_masked_data` names that choice, and is itself the
  licensed `:masking_access` feature (`Settings.get_effective_allow_filter_on_masked_data/1`):
  without the feature every search is unrestricted whatever is stored, so
  `config/1` reads the effective value, never the raw one. When it is off
  (the default, and always the answer while unlicensed), every text filter
  over a sensitive column matches a *masked* form of it instead:

  * headers and query params keep every key, with the value of each masked
    key blanked — so a masked header's NAME still matches, as it is shown;
  * bodies have every span the mask patterns match cut out, via Postgres
    `regexp_replace`;
  * a URL has the values of masked query params blanked, for the filters
    that read the whole URL rather than its path.

  When it is on, or when the tenant masks nothing, `config/1` is `nil` and
  the filters match the columns as stored.

  ## One predicate, three engines

  The same rule is built as Ash expressions (`QueryBuilder`, the WebSocket
  tab, MCP, the JSON:API `HttpExchange` filters), as Ecto dynamics (the
  search timeline, which counts buckets through its own copies of the
  simple filters) and in Elixir (`mask_for_matching/2`, for the rows the
  monitor tabs receive live and match in memory). They must agree: any one
  that matches the stored value is the whole oracle again.

  Every SQL predicate is `raw ILIKE p AND masked ILIKE p`. A match inside
  the masked text that does not straddle a removed span is a substring of
  the raw text, so the raw test only discards rows the masked test would
  also discard, plus matches that exist only across a gap left by a removed
  span — text the screen never shows. It lets Postgres skip the masking
  work on every row that cannot match; measured on a busy tenant-day,
  masking every body cost about 7x a plain body search, the raw-first form
  about 1.1x for a selective term and 3x for a one-letter one.

  What is left is time: a row whose hidden value holds the term costs one
  masking, a row without it none. A filter's terms and a query's conditions
  are bounded and a repeated term counts once
  (`QueryFilters.parse_or_terms/1`, `QueryValidator.max_conditions/0`), so
  a guess cannot be repeated within one search to make that difference
  readable.

  ## Pattern syntax

  Body patterns are written for Elixir's `Regex` (PCRE) and run in Postgres
  (ARE) for search. The two agree only on a subset, and where they differ
  the danger is one-sided: Postgres matching LESS than the screen masks
  leaves the difference searchable. `check_pattern_syntax/1` admits only
  constructs on which Postgres matches the same text or more — `\\b` (a
  backspace in Postgres), lazy quantifiers (Postgres picks the match length
  for the whole expression), `\\S \\D \\W` (complements of Postgres's wider
  classes), `$`, lookarounds and backreferences are refused. The tenant
  validation enforces it at save; a pattern saved before that is still
  applied, because a best-effort strip beats none, and `config/1` raises a
  tenant notification naming it until the list is re-saved.
  """

  require Logger
  require Ash.Expr
  import Ecto.Query, only: [dynamic: 2]

  alias Alternera.BodyPatterns
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Repo
  alias Alternera.Settings

  # Patterns `pattern_problems/1` found usable, and how many it keeps.
  @usable_table Module.concat(__MODULE__, UsablePatterns)
  @usable_limit 1_024

  @type kind :: :headers | :query_params
  @type config :: %{
          header_keys: [String.t()],
          param_keys: [String.t()],
          body_patterns: [String.t()],
          correlation_masked?: boolean()
        }

  @doc """
  The masking configuration for a tenant's searches, or `nil` when a search
  may match the stored columns as they are.
  """
  @spec config(Alternera.DataMasker.scope()) :: config() | nil
  def config(nil), do: nil

  # A viewer who may see the recorded values has nothing to guess by
  # searching, so their searches match what is stored whatever the tenant's
  # allow_filter_on_masked_data says (Alternera.MaskingAccess).
  def config(:unmasked), do: nil

  def config(tenant_id) do
    if Settings.get_effective_allow_filter_on_masked_data(tenant_id) do
      nil
    else
      {body_patterns, problems} =
        tenant_id
        |> Settings.get_mask_body_patterns()
        |> classify_patterns()

      notify_pattern_problems(tenant_id, problems)

      header_keys = downcase_all(Settings.get_mask_headers(tenant_id))

      config = %{
        header_keys: header_keys,
        param_keys: downcase_all(Settings.get_mask_query_params(tenant_id)),
        body_patterns: body_patterns,
        correlation_masked?: correlation_masked?(tenant_id, header_keys)
      }

      if config.header_keys == [] and config.param_keys == [] and body_patterns == [] do
        nil
      else
        config
      end
    end
  end

  # Whether the tenant's correlation header, as named now, is masked.
  defp correlation_masked?(tenant_id, header_keys),
    do: Settings.get_correlation_header(tenant_id) in header_keys

  @doc """
  Whether a search by correlation id must match nothing: the tenant's
  correlation header (`Proxy.CorrelationHeader`) is masked, and a match would
  confirm a guess of its value. A row recorded while the setting named
  another header, which may be masked, is `ash_correlation_visible/3`'s to
  leave out.
  """
  @spec correlation_masked?(config() | nil) :: boolean()
  def correlation_masked?(cfg), do: match?(%{correlation_masked?: true}, cfg)

  @doc """
  Whether a row's correlation id (`column`) is not the value of one of the
  row's own masked request headers (`headers`): what the row's id came from
  is read off the row, since the setting may have named another header when
  it was recorded. `true` when no header is masked. The in-memory twin is in
  `mask_for_matching/2`.
  """
  def ash_correlation_visible(cfg, column, headers) do
    case keys(cfg, :headers) do
      [] ->
        true

      keys ->
        Ash.Expr.expr(
          fragment(
            "NOT EXISTS (SELECT 1 FROM jsonb_each_text(coalesce((?)::jsonb, '{}'::jsonb)) AS h WHERE lower(h.key) = ANY(?::text[]) AND btrim(h.value, E' \\t') = ?)",
            ^headers,
            ^keys,
            ^column
          )
        )
    end
  end

  @doc "Whether `key` (a header or query-param name) is masked, case-insensitively."
  @spec masked_key?(config() | nil, kind(), String.t()) :: boolean()
  def masked_key?(nil, _kind, _key), do: false
  def masked_key?(cfg, kind, key), do: String.downcase(to_string(key)) in keys(cfg, kind)

  # ---- Ash predicates ----------------------------------------------------

  @doc """
  `CAST(column AS TEXT) ILIKE pattern` over a header-shaped or query-param
  JSON column, matched against its masked form. `column` is an Ash
  expression (`Ash.Expr.ref(:request_headers)` or a trailer ref).
  """
  def ash_json_ilike(cfg, column, kind, pattern) do
    raw = Ash.Expr.expr(fragment("CAST(? AS TEXT) ILIKE ?", ^column, ^pattern))

    case keys(cfg, kind) do
      [] ->
        raw

      keys ->
        Ash.Expr.expr(
          ^raw and
            fragment(
              "CAST((SELECT coalesce(jsonb_object_agg(e.key, CASE WHEN lower(e.key) = ANY(?::text[]) THEN '\"\"'::jsonb ELSE e.value END), '{}'::jsonb) FROM jsonb_each(coalesce((?)::jsonb, '{}'::jsonb)) AS e) AS TEXT) ILIKE ?",
              ^keys,
              ^column,
              ^pattern
            )
        )
    end
  end

  @doc "`column ILIKE pattern` over a text body column, matched against its masked form."
  def ash_body_ilike(cfg, column, pattern) do
    raw = Ash.Expr.expr(ilike(^column, ^pattern))

    case body_patterns(cfg) do
      [] -> raw
      patterns -> Ash.Expr.expr(^raw and ilike(^ash_strip_body(column, patterns), ^pattern))
    end
  end

  @doc """
  The URL column with the values of masked query params blanked, for the
  filters that read the whole URL (`eq` / `not_eq`, the all-fields box).
  The pattern is built here from literal names, never from user regex.
  """
  def ash_url(cfg, column) do
    case keys(cfg, :query_params) do
      [] ->
        column

      keys ->
        Ash.Expr.expr(fragment("regexp_replace(?, ?, '\\1', 'gi')", ^column, ^url_regex(keys)))
    end
  end

  defp ash_strip_body(column, patterns) do
    Enum.reduce(patterns, column, fn pattern, acc ->
      Ash.Expr.expr(fragment("regexp_replace(?, ?, '', 'g')", ^acc, ^pattern))
    end)
  end

  # ---- Ecto predicates (search timeline) -----------------------------------

  @doc "`ash_json_ilike/4` as an Ecto dynamic over `field` of the first binding."
  def ecto_json_ilike(cfg, field, kind, pattern) do
    raw = dynamic([e], fragment("CAST(? AS TEXT) ILIKE ?", field(e, ^field), ^pattern))

    case keys(cfg, kind) do
      [] ->
        raw

      keys ->
        dynamic(
          [e],
          ^raw and
            fragment(
              "CAST((SELECT coalesce(jsonb_object_agg(e.key, CASE WHEN lower(e.key) = ANY(?::text[]) THEN '\"\"'::jsonb ELSE e.value END), '{}'::jsonb) FROM jsonb_each(coalesce((?)::jsonb, '{}'::jsonb)) AS e) AS TEXT) ILIKE ?",
              ^keys,
              field(e, ^field),
              ^pattern
            )
        )
    end
  end

  @doc "`ash_body_ilike/3` as an Ecto dynamic over `field` of the first binding."
  def ecto_body_ilike(cfg, field, pattern) do
    raw = dynamic([e], ilike(field(e, ^field), ^pattern))

    case body_patterns(cfg) do
      [] ->
        raw

      patterns ->
        stripped =
          Enum.reduce(patterns, dynamic([e], field(e, ^field)), fn p, acc ->
            dynamic([e], fragment("regexp_replace(?, ?, '', 'g')", ^acc, ^p))
          end)

        dynamic([e], ^raw and fragment("? ILIKE ?", ^stripped, ^pattern))
    end
  end

  # ---- In memory (live monitor rows) ---------------------------------------

  @doc """
  A live row as the in-memory filters of the monitor tabs must see it:
  masked header and query-param values blanked, masked body spans removed —
  the forms the SQL predicates match. `nil` config returns the row as is.
  Handles HTTP exchange rows (`request_headers`, `response_headers`,
  `query_params`, the text bodies and their previews) and WebSocket message
  rows (`payload_text`, `payload_preview`); absent keys are left absent.
  """
  def mask_for_matching(row, nil), do: row

  def mask_for_matching(%{} = row, cfg) do
    hidden? = correlation_masked?(cfg) or correlation_of_masked?(row, cfg.header_keys)

    row
    |> update_present([:request_headers, :response_headers], &blank_keys(&1, cfg.header_keys))
    |> update_present([:query_params], &blank_keys(&1, cfg.param_keys))
    |> update_present([:correlation_id], &if(hidden?, do: "", else: &1))
    |> update_present(
      [
        :request_text_body,
        :response_text_body,
        :request_body_preview,
        :response_body_preview,
        :payload_text,
        :payload_preview
      ],
      &remove_spans(&1, cfg.body_patterns)
    )
  end

  # `ash_correlation_visible/3`, negated, on a live row.
  defp correlation_of_masked?(%{correlation_id: id, request_headers: %{} = headers}, keys)
       when is_binary(id) do
    Enum.any?(headers, fn {name, value} ->
      is_binary(value) and String.trim(value) == id and String.downcase(to_string(name)) in keys
    end)
  end

  defp correlation_of_masked?(_row, _keys), do: false

  defp update_present(row, keys, fun) do
    Enum.reduce(keys, row, fn key, acc ->
      case Map.fetch(acc, key) do
        {:ok, value} when is_map(value) or is_binary(value) -> Map.put(acc, key, fun.(value))
        _ -> acc
      end
    end)
  end

  defp blank_keys(%{} = map, []), do: map

  defp blank_keys(%{} = map, keys) do
    Map.new(map, fn {k, v} ->
      if String.downcase(to_string(k)) in keys, do: {k, ""}, else: {k, v}
    end)
  end

  defp blank_keys(other, _keys), do: other

  defp remove_spans(body, []), do: body

  defp remove_spans(body, patterns) when is_binary(body) do
    BodyPatterns.remove(
      body,
      patterns,
      "[MaskedSearch] Mask regex failed to compile; live row matched UNMASKED."
    )
  end

  defp remove_spans(other, _patterns), do: other

  # ---- Pattern syntax --------------------------------------------------------

  @doc """
  `:ok` when `pattern` uses only regex syntax on which Postgres matches the
  same text as Elixir's `Regex`, or more; `{:error, reason}` naming the
  first construct outside it. See the moduledoc.

  Admitted: a leading `(?i)`, a leading `^`, literal characters, `.`,
  escaped punctuation, `\\s \\d \\w \\t \\n \\r \\f \\v`, bracket classes
  (negated or not) of literals, ranges and `\\s \\d \\w`, groups `( )` and
  `(?: )`, alternation `|`, and greedy `* + ? {n} {n,} {n,m}`.
  """
  @spec check_pattern_syntax(String.t()) :: :ok | {:error, String.t()}
  def check_pattern_syntax(pattern) when is_binary(pattern) do
    rest =
      case pattern do
        "(?i)" <> rest -> rest
        rest -> rest
      end

    rest =
      case rest do
        "^" <> rest -> rest
        rest -> rest
      end

    scan(rest, 0, false)
  end

  @shorthand ~c"sdw"
  @control ~c"tnrfv"
  @negated_shorthand ~c"SDW"

  defp scan("", 0, _atom?), do: :ok
  defp scan("", _depth, _atom?), do: {:error, "unbalanced parenthesis"}

  defp scan("\\" <> <<c::utf8, rest::binary>>, depth, _atom?) do
    cond do
      c in @shorthand or c in @control ->
        scan(rest, depth, true)

      c in @negated_shorthand ->
        {:error,
         "\\#{<<c::utf8>>} matches less in Postgres than on screen; " <>
           "use a negated class such as [^\\s] instead"}

      c == ?b ->
        {:error, "\\b is a backspace in Postgres, not a word boundary"}

      not alnum?(c) ->
        scan(rest, depth, true)

      true ->
        {:error, "\\#{<<c::utf8>>} is not supported"}
    end
  end

  defp scan("\\", _depth, _atom?), do: {:error, "trailing backslash"}

  defp scan("[" <> rest, depth, _atom?) do
    with {:ok, rest} <- scan_class(rest), do: scan(rest, depth, true)
  end

  defp scan("(?:" <> rest, depth, _atom?), do: scan(rest, depth + 1, false)

  defp scan("(?" <> _rest, _depth, _atom?),
    do: {:error, "only (?: ) groups and a leading (?i) are supported"}

  defp scan("(" <> rest, depth, _atom?), do: scan(rest, depth + 1, false)
  defp scan(")" <> _rest, 0, _atom?), do: {:error, "unbalanced parenthesis"}
  defp scan(")" <> rest, depth, _atom?), do: scan(rest, depth - 1, true)
  defp scan("|" <> rest, depth, _atom?), do: scan(rest, depth, false)
  defp scan("." <> rest, depth, _atom?), do: scan(rest, depth, true)
  defp scan("^" <> _rest, _depth, _atom?), do: {:error, "^ is supported only at the start"}
  defp scan("$" <> _rest, _depth, _atom?), do: {:error, "$ is not supported"}

  defp scan(<<q, rest::binary>>, depth, atom?) when q in ~c"*+?" do
    if atom?, do: after_quantifier(rest, depth), else: {:error, "nothing to repeat"}
  end

  defp scan("{" <> rest, depth, atom?) do
    case Regex.run(~r/\A(\d+)(,(\d*))?\}/, rest) do
      [whole | _] when atom? ->
        after_quantifier(
          binary_part(rest, byte_size(whole), byte_size(rest) - byte_size(whole)),
          depth
        )

      [_ | _] ->
        {:error, "nothing to repeat"}

      nil ->
        {:error, "a literal { must be escaped"}
    end
  end

  defp scan("}" <> _rest, _depth, _atom?), do: {:error, "a literal } must be escaped"}
  defp scan("]" <> _rest, _depth, _atom?), do: {:error, "a literal ] must be escaped"}
  defp scan(<<_c::utf8, rest::binary>>, depth, _atom?), do: scan(rest, depth, true)

  # A quantifier may not be followed by another: `?` makes it lazy (Postgres
  # then picks the shortest match for the whole expression) and `+`
  # possessive (not supported by Postgres).
  defp after_quantifier("?" <> _rest, _depth), do: {:error, "lazy quantifiers are not supported"}

  defp after_quantifier("+" <> _rest, _depth),
    do: {:error, "possessive quantifiers are not supported"}

  defp after_quantifier(rest, depth), do: scan(rest, depth, false)

  defp scan_class(rest) do
    rest =
      case rest do
        "^" <> r -> r
        r -> r
      end

    # A `]` right after `[` or `[^` is a literal in both dialects.
    rest =
      case rest do
        "]" <> r -> r
        r -> r
      end

    scan_class_items(rest)
  end

  defp scan_class_items(""), do: {:error, "unterminated character class"}
  defp scan_class_items("]" <> rest), do: {:ok, rest}

  defp scan_class_items("[" <> _rest),
    do: {:error, "escape [ inside a character class; POSIX classes are not supported"}

  defp scan_class_items("\\" <> <<c::utf8, rest::binary>>) do
    cond do
      c in @shorthand or c in @control or not alnum?(c) ->
        scan_class_items(rest)

      c in @negated_shorthand ->
        {:error, "\\#{<<c::utf8>>} is not allowed inside [ ] in Postgres"}

      true ->
        {:error, "\\#{<<c::utf8>>} is not supported"}
    end
  end

  defp scan_class_items("\\"), do: {:error, "trailing backslash"}
  defp scan_class_items(<<_c::utf8, rest::binary>>), do: scan_class_items(rest)

  defp alnum?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9

  # ---- Postgres regex validity -------------------------------------------

  @doc """
  `:ok`, or `{:error, reason}` with Postgres's own message for a pattern its
  regex engine rejects.
  """
  @spec check_postgres_regex(String.t()) :: :ok | {:error, String.t()}
  def check_postgres_regex(pattern) when is_binary(pattern) do
    case Repo.query("SELECT regexp_replace('', $1, '', 'g')", [pattern]) do
      {:ok, _result} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{message: message}}} ->
        {:error, message}

      {:error, error} ->
        Logger.error(
          "Could not check mask pattern #{inspect(pattern)} against Postgres: #{inspect(error)}"
        )

        {:error, "could not be checked against the database: #{inspect(error)}"}
    end
  end

  # A rejection is the expected answer for a list holding a bad pattern, so it
  # is not logged here: `check_postgres_regex/1` then asks per pattern and
  # logs what deserves it.
  defp postgres_accepts_all?([]), do: true

  defp postgres_accepts_all?(patterns) do
    match?(
      {:ok, _result},
      Repo.query(
        "SELECT count(regexp_replace('', p, '', 'g')) FROM unnest($1::text[]) AS p",
        [patterns]
      )
    )
  end

  @doc """
  The saved body patterns that cannot be kept out of search, as
  `{pattern, reason}` — outside the syntax `check_pattern_syntax/1` admits,
  or rejected by Postgres. The Data Masking settings card shows it. Empty for
  a list the validation would accept.

  A problem is never cached: every list with one is checked afresh. A list
  whose every pattern this node has already found usable (passes the syntax
  check and Postgres accepted it) is answered without a round trip.
  """
  #
  # Postgres is asked about the whole list in one query first. A list it
  # accepts — the usual case, and the defaults' fourteen patterns — costs that
  # one round trip instead of one per pattern; only when it rejects the batch
  # is each pattern asked alone, to find which and say why.
  #
  # A pattern found usable is remembered in `@usable_table`, and only then:
  # whether Postgres accepts a fixed string does not change while the node
  # runs. So the defaults every new tenant is created with, and every render
  # of the settings card of a tenant that kept them, are checked against
  # Postgres once per node rather than once per call. This runs on patterns
  # nobody has saved yet (every validation of the Privacy form), so the table
  # holds at most `@usable_limit` of them and, once full, remembers no more:
  # a pattern it does not hold is checked against Postgres, as before. The
  # gated search's own `:persistent_term` entry (`pattern_status/1`), written
  # only for saved patterns, counts as known too.
  @spec pattern_problems([String.t()]) :: [{String.t(), String.t()}]
  def pattern_problems(patterns) when is_list(patterns) do
    patterns = Enum.filter(patterns, &is_binary/1)

    if Enum.all?(patterns, &known_usable?/1) do
      []
    else
      check_postgres =
        if postgres_accepts_all?(patterns),
          do: fn _pattern -> :ok end,
          else: &check_postgres_regex/1

      problems =
        for pattern <- patterns,
            {:error, reason} <- [
              with(:ok <- check_pattern_syntax(pattern), do: check_postgres.(pattern))
            ],
            do: {pattern, reason}

      if problems == [], do: Enum.each(patterns, &remember_usable/1)
      problems
    end
  end

  def pattern_problems(_patterns), do: []

  @doc "The `SystemNotifications` reference id of a tenant's bad-pattern notification."
  @spec pattern_notification_reference(Ash.UUID.t() | String.t()) :: String.t()
  def pattern_notification_reference(tenant_id), do: "masked_search_pattern:#{tenant_id}"

  # Splits the saved patterns into the ones that go into a query and the
  # problems found on the way, `{pattern, reason}`. A pattern outside the
  # supported syntax (saved before the check existed) is still used — a
  # best-effort strip beats none — but reported; one Postgres rejects is
  # dropped and reported.
  #
  # The status is remembered per pattern in `:persistent_term`: this runs
  # for every gated search, and reads there are free. A `put` costs a global
  # GC pass, but happens once per distinct pattern string ever seen on the
  # node — tenant admins' saved mask patterns, a small and slow-changing set
  # — and entries are never evicted. If pattern churn ever makes that set
  # large, move this to an ETS table. A Postgres rejection is not
  # remembered, so it is re-probed next time: a transient DB error must not
  # pin a good pattern as bad.
  defp classify_patterns(patterns) when is_list(patterns) do
    {usable, problems} =
      Enum.reduce(patterns, {[], []}, fn pattern, {usable, problems} ->
        case pattern_status(pattern) do
          :ok -> {[pattern | usable], problems}
          {:applied, reason} -> {[pattern | usable], [{pattern, reason} | problems]}
          {:dropped, reason} -> {usable, [{pattern, reason} | problems]}
        end
      end)

    {Enum.reverse(usable), Enum.reverse(problems)}
  end

  defp classify_patterns(_patterns), do: {[], []}

  @doc """
  Creates the table of patterns `pattern_problems/1` found usable; the
  application calls it once at start. Without it nothing is remembered.
  """
  @spec init_cache() :: :ok
  def init_cache do
    if :ets.whereis(@usable_table) == :undefined do
      :ets.new(@usable_table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  rescue
    # Two callers racing to create the table: the loser finds it made.
    ArgumentError -> :ok
  end

  defp known_usable?(pattern) do
    :persistent_term.get({__MODULE__, :usable, pattern}, :unknown) == :ok or
      (:ets.whereis(@usable_table) != :undefined and :ets.member(@usable_table, pattern))
  end

  # Stops at `@usable_limit`: past it a pattern is simply checked again next
  # time. Two writers racing at the limit can pass it by one each, which
  # keeps it bounded all the same.
  defp remember_usable(pattern) do
    if :ets.whereis(@usable_table) != :undefined and
         :ets.info(@usable_table, :size) < @usable_limit do
      :ets.insert(@usable_table, {pattern})
    end

    :ok
  end

  defp pattern_status(pattern) when is_binary(pattern) do
    key = {__MODULE__, :usable, pattern}

    case :persistent_term.get(key, :unknown) do
      :unknown ->
        syntax = check_pattern_syntax(pattern)

        case {syntax, check_postgres_regex(pattern)} do
          {:ok, :ok} ->
            :persistent_term.put(key, :ok)
            :ok

          {{:error, reason}, :ok} ->
            Logger.warning(
              "[MaskedSearch] Mask pattern uses syntax Postgres may read differently " <>
                "(#{reason}); search excludes what Postgres matches, which can be less " <>
                "than the screen masks. Re-save it on the tenant's Privacy page. " <>
                "pattern=#{inspect(pattern)}"
            )

            status = {:applied, reason}
            :persistent_term.put(key, status)
            status

          {syntax, {:error, postgres_reason}} ->
            # SECURITY: the spans this pattern masks stay searchable until
            # it is fixed.
            Logger.warning(
              "[MaskedSearch] Mask pattern is not a valid Postgres regex and is NOT " <>
                "excluded from search; fix it on the tenant's Privacy page. " <>
                "pattern=#{inspect(pattern)}, reason=#{inspect(postgres_reason)}"
            )

            # The reason the notification carries is the one the settings
            # card shows (`pattern_problems/1`): the syntax check's when
            # it fails, Postgres's own otherwise.
            reason =
              case syntax do
                :ok -> postgres_reason
                {:error, syntax_reason} -> syntax_reason
              end

            {:dropped, reason}
        end

      status ->
        status
    end
  end

  defp pattern_status(_pattern), do: {:dropped, "not a string"}

  # A log line is read by whoever reads logs; a tenant admin is not that
  # person, and nothing else pushed them to re-save a pattern the check
  # would refuse today. The notification is raised once per problem list
  # per node (`SystemNotifications.upsert/5` deduplicates across nodes) and
  # resolved by the Tenant resource when `mask_body_patterns` is saved,
  # which the validation only allows once every pattern passes.
  defp notify_pattern_problems(_tenant_id, []), do: :ok

  defp notify_pattern_problems(tenant_id, problems) do
    key = {__MODULE__, :notified, tenant_id}

    if :persistent_term.get(key, nil) != problems do
      lines =
        Enum.map_join(problems, "\n", fn {pattern, reason} -> "#{pattern} — #{reason}" end)

      # Cache the outcome, not the attempt: an `:error` (already logged) is
      # retried on the next gated search, or one transient write failure
      # would silence the notification for as long as the list stands.
      result =
        SystemNotifications.upsert(
          pattern_notification_reference(tenant_id),
          :warning,
          "A masked body pattern cannot be kept out of search",
          "Search cannot exclude what these patterns mask on screen, so a masked " <>
            "value may be confirmed by searching for it. Open Privacy, " <>
            "edit the body patterns and save; the form names what to change.\n" <> lines,
          tenant_id: tenant_id,
          category: :security,
          link: "/tenants/#{tenant_id}?tenants_tab=privacy",
          link_text: "Privacy",
          metadata: %{"patterns" => Enum.map(problems, fn {pattern, _} -> pattern end)}
        )

      if result != :error, do: :persistent_term.put(key, problems)
    end

    :ok
  end

  # ---- helpers -------------------------------------------------------------

  # Header keys are stored in their original casing (RFC 9110 §5.1 names are
  # case-insensitive) and query-param keys as sent; `DataMasker` matches both
  # against the downcased list, so every comparison here is on the
  # downcased key.
  defp keys(nil, _kind), do: []
  defp keys(%{param_keys: keys}, :query_params), do: keys
  defp keys(%{header_keys: keys}, :headers), do: keys

  defp body_patterns(nil), do: []
  defp body_patterns(%{body_patterns: patterns}), do: patterns

  # `([?&](?:name|name)=)[^&#]*` with every name's non-alphanumerics escaped:
  # a backslash before a non-alphanumeric is a literal in Postgres AREs.
  # `DataMasker.mask_url_query/2` decodes a param name before comparing it,
  # so `tok%65n=` is masked on screen; the SQL side must blank it too, or a
  # whole-URL filter confirms the value through the encoded spelling. Every
  # character of a name therefore matches itself or its percent-encoding,
  # per UTF-8 byte (`%C3%A9` for `é`), and a space also `+`; the `i` flag
  # covers the hex case.
  defp url_regex(keys) do
    names = Enum.map_join(keys, "|", &name_regex/1)
    "([?&](?:" <> names <> ")=)[^&#]*"
  end

  defp name_regex(name) do
    for <<c::utf8 <- name>>, into: "" do
      char = <<c::utf8>>
      literal = if alnum?(c), do: char, else: "\\" <> char
      encoded = for <<byte <- char>>, into: "", do: "%" <> Base.encode16(<<byte>>)
      # `URI.decode_www_form/1` also reads `+` as a space.
      plus = if c == ?\s, do: "|\\+", else: ""
      "(?:" <> literal <> "|" <> encoded <> plus <> ")"
    end
  end

  defp downcase_all(list) when is_list(list), do: Enum.map(list, &String.downcase(to_string(&1)))
  defp downcase_all(_), do: []
end
