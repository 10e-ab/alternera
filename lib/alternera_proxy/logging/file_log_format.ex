defmodule AlterneraProxy.Logging.FileLogFormat do
  @moduledoc """
  The `:logger_formatter` template for the rotating file handlers
  (`logs/debug.log`, `logs/alternera_proxy.log`, `logs/error.log`).

  The console formatter is configured with `$metadata` and a metadata key
  list (`config :logger, :default_formatter`), so `request_id`, `con_id`,
  `ten_id` and `exch_id` render there. The file handlers use Erlang's
  `:logger_formatter` with their own template, and that template used to be
  `time level msg` — none of the request metadata ever reached `logs/`,
  which in a release is where everyone looks. This module builds the file
  template FROM the console's metadata list so the two cannot drift: adding
  a key to `:default_formatter` puts it in the files too.

  Each key renders as `key=value ` only when present (the
  `{key, if_exists, else}` conditional form), matching the console's
  `key=value` rendering.
  """

  @doc "Metadata keys rendered by both the console and the file handlers."
  @spec metadata_keys() :: [atom()]
  def metadata_keys do
    :logger
    |> Application.get_env(:default_formatter, [])
    |> Keyword.get(:metadata, [])
    |> List.wrap()
    |> Enum.filter(&is_atom/1)
  end

  @doc """
  `:logger_formatter` template: `time level key=value ... msg\\n`, with each
  metadata key emitted only when the event carries it.
  """
  @spec template() :: [term()]
  def template do
    metadata_parts =
      Enum.flat_map(metadata_keys(), fn key ->
        [{key, [Atom.to_string(key), "=", key, " "], []}]
      end)

    [:time, " ", :level, " "] ++ metadata_parts ++ [:msg, "\n"]
  end

  @doc "Formatter config for `:logger.add_handler/3`: `{__MODULE__, config}`."
  @spec formatter_config() :: map()
  def formatter_config, do: %{template: template(), single_line: true}

  # ── :logger formatter callbacks ──────────────────────────────────────
  #
  # `:logger_formatter` prints a binary metadata value with `~tp`, so a
  # tenant id rendered as `ten_id=<<"...">>`. This module fronts it: the
  # rendered metadata keys are converted to charlists (printed verbatim),
  # then the event is handed to `:logger_formatter` with the same config.

  @doc false
  @spec format(:logger.log_event(), map()) :: :unicode.chardata()
  def format(%{meta: meta} = event, config) do
    meta =
      Enum.reduce(metadata_keys(), meta, fn key, acc ->
        case acc do
          %{^key => value} when is_binary(value) ->
            Map.put(acc, key, String.to_charlist(value))

          _ ->
            acc
        end
      end)

    :logger_formatter.format(%{event | meta: meta}, config)
  end

  @doc false
  @spec check_config(map()) :: :ok | {:error, term()}
  def check_config(config), do: :logger_formatter.check_config(config)
end
