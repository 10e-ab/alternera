defmodule AlterneraProxy.Plugin.Secret do
  @moduledoc """
  A tenant secret's value, for the step that must use it in-process: an
  HMAC or JWT signing key, a password a native driver takes. Every other
  step leaves `{{secret.NAME}}` as written and the proxy puts the value in
  where the request leaves it (`Plugin.Template`).

  Only a field the schema declares `reveal: true` may be revealed
  (`reveal/3`, or every reference of a text with `values/4`); the
  struct's `Inspect` prints `#Plugin.Secret<NAME>` and `Jason.Encoder`
  refuses it, so a log line, a crash report or an output cannot carry the
  value. `value/1` unwraps it where it is used.
  """

  alias AlterneraProxy.Plugin.Host

  @enforce_keys [:name, :value]
  defstruct [:name, :value]

  @type t :: %__MODULE__{name: String.t(), value: String.t()}

  @reference ~r/\A\{\{secret\.([A-Za-z0-9_]+)(?:\.[A-Za-z0-9_-]{22})?\}\}\z/
  # Every tenant variable reference of a text (`values/4`).
  @references ~r/\{\{(secret\.)?([A-Z0-9_]+)\}\}/
  # The shortest secret `scrub/2` replaces.
  @min_scrubbed_bytes 4

  @doc """
  The secret `text` references, `text` being the value of the step's
  setting `key`: `{{secret.NAME}}`, stamped or not, and nothing else.
  `{:error, message}` when `text` is not one reference or the tenant has
  no such secret. Raises `ArgumentError` when the plugin's schema does not
  declare `key` `reveal: true`.
  """
  @spec reveal(map(), String.t(), term()) :: {:ok, t()} | {:error, String.t()}
  def reveal(context, key, text) do
    unless key in Map.get(context, :reveal_keys, []) do
      raise ArgumentError,
            "#{key} is not declared reveal: true in the plugin's settings_schema/0"
    end

    case is_binary(text) && Regex.run(@reference, text) do
      [_whole, name] ->
        case Host.impl().reveal_secret(name, context) do
          {:ok, value} -> {:ok, %__MODULE__{name: name, value: value}}
          {:error, message} -> {:error, message}
        end

      _other ->
        {:error, "#{key} is not one secret reference ({{secret.NAME}})"}
    end
  end

  @doc """
  Whether `text` is exactly one secret reference, `{{secret.NAME}}`,
  stamped or not: what `reveal/3` accepts.
  """
  @spec reference?(term()) :: boolean()
  def reference?(text) when is_binary(text), do: Regex.match?(@reference, text)
  def reference?(_text), do: false

  @doc """
  The values of every tenant variable `text` references, for a step that
  hands a whole text and its values to something outside the proxy that
  resolves them itself (a Camel step's written routes, which the host
  builds with the values as Camel properties). `text` is the value of
  `plugin`'s setting `key`, which its schema must declare `reveal: true`.

  Returns `{values, errors}`: `values` maps `NAME` to a plain variable's
  value and `secret.NAME` to a secret's, each reference once; `errors` says
  why each reference that did not resolve did not (not defined, a plain
  one written as a secret, a secret that cannot be decrypted). Raises
  `ArgumentError` when `key` is not declared `reveal: true`.

  The secrets come back as text, not wrapped: the caller sends them on and
  must scrub them from what comes back (`scrub/2`). Never log, record or
  output them.
  """
  @spec values(module(), String.t(), String.t() | nil, String.t()) ::
          {%{String.t() => String.t()}, [String.t()]}
  def values(plugin, key, tenant_id, text) when is_binary(text) do
    unless Enum.any?(plugin.settings_schema(), &match?(%{key: ^key, reveal: true}, &1)) do
      raise ArgumentError,
            "#{key} is not declared reveal: true in #{inspect(plugin)}.settings_schema/0"
    end

    refs =
      text
      |> references()
      |> Enum.reduce(%{plain: [], secret: []}, fn
        "{{secret." <> name, acc -> add_ref(acc, :secret, String.trim_trailing(name, "}}"))
        "{{" <> name, acc -> add_ref(acc, :plain, String.trim_trailing(name, "}}"))
      end)

    if refs == %{plain: [], secret: []},
      do: {%{}, []},
      else: Host.impl().tenant_var_values(tenant_id, refs)
  end

  @doc """
  The names of the tenant's variables and secrets, never their values:
  `%{plain: names, secret: names}`, each sorted, for an editor that
  completes `{{NAME}}` and `{{secret.NAME}}`. A nil tenant has none.
  """
  @spec names(String.t() | nil) :: %{plain: [String.t()], secret: [String.t()]}
  def names(tenant_id), do: Host.impl().tenant_var_names(tenant_id)

  @doc """
  The tenant variable references of `text`, `{{NAME}}` and
  `{{secret.NAME}}`, each once, in the order they first appear: what
  `values/4` resolves, for a plugin that lists them (its templates).
  """
  @spec references(String.t()) :: [String.t()]
  def references(text) when is_binary(text) do
    @references |> Regex.scan(text) |> Enum.map(&hd/1) |> Enum.uniq()
  end

  defp add_ref(acc, kind, name) do
    if name in acc[kind], do: acc, else: Map.update!(acc, kind, &(&1 ++ [name]))
  end

  @doc """
  `text` with each secret of `values` (`values/4`, the `secret.NAME` keys)
  replaced by its reference, `{{secret.NAME}}` (the longest match at a place wins), as written
  and in its URL-encoded forms (form and percent encoding, upper and
  lower-case hex): a value in a URI may come back encoded. A value
  shorter than #{@min_scrubbed_bytes} bytes is left: it would match
  ordinary text. Anything but text comes back as it is; a map, list or
  tuple is scrubbed at any depth, a map's keys too.
  """
  @spec scrub(term(), %{String.t() => String.t()}) :: term()
  def scrub(value, values) do
    case scrubbed(values) do
      forms when forms == %{} -> value
      forms -> scrub_with(value, {:binary.compile_pattern(Map.keys(forms)), forms})
    end
  end

  # Each form of each secret to its reference. One pass replaces them all,
  # the longest match at a place winning (String.replace/4 with a list).
  defp scrubbed(values) do
    for {"secret." <> _name = key, value} <- values,
        is_binary(value) and byte_size(value) >= @min_scrubbed_bytes,
        form <- forms(value),
        reduce: %{} do
      acc -> Map.put_new(acc, form, "{{" <> key <> "}}")
    end
  end

  defp forms(value) do
    form = URI.encode_www_form(value)
    percent = String.replace(form, "+", "%20")
    Enum.uniq([value, form, percent, lower_hex(form), lower_hex(percent)])
  end

  defp lower_hex(encoded),
    do: Regex.replace(~r/%[0-9A-F]{2}/, encoded, &String.downcase/1)

  defp scrub_with(text, {pattern, forms}) when is_binary(text),
    do: String.replace(text, pattern, &Map.fetch!(forms, &1))

  defp scrub_with(map, secrets) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {scrub_with(k, secrets), scrub_with(v, secrets)} end)

  defp scrub_with(list, secrets) when is_list(list), do: Enum.map(list, &scrub_with(&1, secrets))

  defp scrub_with(tuple, secrets) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> scrub_with(secrets) |> List.to_tuple()

  defp scrub_with(other, _secrets), do: other

  @doc "The value, for the call that uses it. Never log, record or output it."
  @spec value(t()) :: String.t()
  def value(%__MODULE__{value: value}), do: value

  defimpl Inspect do
    def inspect(%{name: name}, _opts), do: "#Plugin.Secret<#{name}>"
  end

  defimpl Jason.Encoder do
    def encode(%{name: name}, _opts),
      do: raise(ArgumentError, "the secret #{name} cannot be encoded")
  end
end
