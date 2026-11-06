defmodule AlterneraProxy.Plugins.RateLimit do
  @moduledoc """
  Refuses a request at once when its key is over a rate: `requests` per
  `per_seconds` with `burst` at once, counted per key by
  `Proxy.CallerLimits.Rate`, the counter a usage plan's rate uses.

      %{"id" => "per-caller", "plugin" => "rate_limit",
        "settings" => %{"requests" => 10, "per_seconds" => 1, "burst" => 20,
                        "key" => "${caller.key}"}}

  `key` is a template (`${caller.key}` by default; `${client_ip}`,
  `${path}`, `${var.<name>}` for a header a Set step read, a plain tenant
  variable), resolved per request; a key that resolves empty is one key
  that every such request shares, so callers with no caller key (the
  anonymous ones) are still counted, together. The counter's bucket is the step's
  own, `step:<pipeline_id>/<step_id>`, so two steps never share counts,
  and a usage plan's counts are apart from every step's.

  Over the rate the step fails `rate_limited`, error.status 429, and the
  answer's `Retry-After` says when the key may pass again; a try's catch
  or On error may answer otherwise. A dry run, a preview and a pipeline
  test count nothing and pass.

  The rate is counted per node.
  """

  use AlterneraProxy.Plugin,
    id: "rate_limit",
    docs: "rate_limit/docs/user.md",
    name: "Rate limit",
    description:
      "Refuses a request at once (429, Retry-After) when its key, the caller by default, is over a rate of requests per period.",
    feature: nil

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template
  alias AlterneraProxy.Proxy.CallerLimits.Fields
  alias AlterneraProxy.Proxy.CallerLimits.Rate

  @keys ~w(requests per_seconds burst key)
  @default_key "${caller.key}"
  @max_key_bytes 256
  @max_requests 1_000_000
  @max_per_seconds 3_600

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known_keys(settings),
         {:ok, requests} <- integer(settings, "requests", 1, @max_requests, true),
         {:ok, per_seconds} <- integer(settings, "per_seconds", 1, @max_per_seconds, true),
         {:ok, burst} <- integer(settings, "burst", 1, @max_requests, false),
         {:ok, key} <- key(Map.get(settings, "key")) do
      {:ok,
       %{
         rate: %{requests: requests, per_seconds: per_seconds, burst: burst || requests},
         key: key
       }}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Rate limit settings must be an object"]}

  defp known_keys(settings) do
    case Map.keys(settings) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Rate limit setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp integer(settings, name, min, max, required?) do
    case Map.get(settings, name) do
      nil when required? -> {:error, "#{name} is required"}
      nil -> {:ok, nil}
      "" when not required? -> {:ok, nil}
      value when is_integer(value) and value >= min and value <= max -> {:ok, value}
      value when is_binary(value) -> parse(name, value, min, max)
      _value -> {:error, "#{name} must be a whole number from #{min} to #{max}"}
    end
  end

  defp parse(name, value, min, max) do
    case Integer.parse(String.trim(value)) do
      {number, ""} when number >= min and number <= max -> {:ok, number}
      _ -> {:error, "#{name} must be a whole number from #{min} to #{max}"}
    end
  end

  defp key(nil), do: {:ok, @default_key}
  defp key(""), do: {:ok, @default_key}
  defp key(key) when is_binary(key) and byte_size(key) <= @max_key_bytes, do: {:ok, key}
  defp key(key) when is_binary(key), do: {:error, "the key is over #{@max_key_bytes} bytes"}
  defp key(_key), do: {:error, "the key must be text"}

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  # The key template reads the exchange (`${caller.key}`, `${var.…}`), so
  # the context carries its view.
  @impl true
  def exchange?(_opts), do: true

  @impl true
  def request(request, _opts, %{dry_run?: true}), do: {:cont, request}
  def request(request, _opts, %{test_run?: true}), do: {:cont, request}

  def request(request, opts, context) do
    view = Map.get(context, :view) || Location.empty_view()
    key = Template.resolve(opts.key, view, allow_secret?: false)
    bucket = "step:#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}"

    case Rate.check({Map.get(context, :tenant_id), bucket, key}, opts.rate, Rate.now()) do
      {:ok, _state} ->
        {:cont, request}

      {:refuse, retry_ms, _state} ->
        {:error, "rate_limited", "over the rate of #{describe_rate(opts.rate)}",
         %{status: 429, retry_after_ms: Fields.seconds(retry_ms) * 1000}}
    end
  end

  @impl true
  def templates(settings) when is_map(settings) do
    case Map.get(settings, "key") do
      key when is_binary(key) and key != "" -> [{key, :plain}]
      _ -> []
    end
  end

  def templates(_settings), do: []

  @impl true
  def exchange_templates(settings) when is_map(settings) do
    case Map.get(settings, "key") do
      key when is_binary(key) -> [{"key", key}]
      _ -> []
    end
  end

  def exchange_templates(_settings), do: []

  @impl true
  def editor, do: {:builtin, :rate_limit}

  @impl true
  def settings_schema do
    [
      %{
        key: "requests",
        type: :integer,
        required: true,
        range: {1, @max_requests},
        description: "How many requests one key may send per `per_seconds`."
      },
      %{
        key: "per_seconds",
        type: :integer,
        required: true,
        range: {1, @max_per_seconds},
        description: "The rate's period in seconds."
      },
      %{
        key: "burst",
        type: :integer,
        required: false,
        range: {1, @max_requests},
        description: "How many may pass at once after a quiet spell; `requests` when left out."
      },
      %{
        key: "key",
        type: :string,
        required: false,
        description:
          "What is counted apart, a template (`${caller.key}` by default, `${client_ip}`, `${var.<name>}`; never a secret), at most #{@max_key_bytes} bytes. A key that resolves empty is one key shared by every such request."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    case init(settings) do
      {:ok, %{rate: rate, key: key}} -> "Rate limit: #{describe_rate(rate)} per #{key}"
      {:error, _errors} -> "Rate limit"
    end
  end

  def describe(_settings), do: "Rate limit"

  defp describe_rate(%{requests: n, per_seconds: s, burst: b}) do
    base = "#{n} per #{s} s"
    if b == n, do: base, else: base <> ", burst #{b}"
  end

  @impl true
  def raises(_settings), do: ["rate_limited"]
end
