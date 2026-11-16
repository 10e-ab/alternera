defmodule AlterneraProxy.Licensing.License do
  @moduledoc """
  A parsed and verified licence key.

  A key is one opaque string an operator pastes into the web UI (the first-run
  setup page, a tenant's Configuration tab or the admin panel's License tab):

      RPL1-<base64url(payload <> signature)>

  The payload is a JSON object and the signature is 64 bytes of Ed25519 over
  the payload bytes exactly as embedded, so no canonicalisation is needed on
  either side. `RPL1-` is the format version; a future format changes the
  prefix rather than the meaning of an existing field.

  Payload fields:

  * `v` — payload version, `1`.
  * `id` — an opaque identifier for the key (`lic_…`), named in logs,
    notifications and the admin panel so a key can be talked about without
    quoting it.
  * `name` — the licensee, shown in the admin panel.
  * `issued` — ISO date, informational.
  * `expires` — ISO date, the last day the key is valid. Licensed features
    keep working through a grace period of `grace_days/0` after it, with a
    notification every run of `Workers.LicenseExpiryChecker`, so a late
    renewal is an alert and not an outage.
  * `features` — optional list of feature names. Absent (or `null`) means the
    key licenses every feature. Present, it licenses only those, and
    `Licensing.pro?/0` stays `false`. A feature since renamed is read
    under its new name (`renamed_features/0`), so a key issued before the
    rename keeps licensing it.

  The signature is checked against the public key `Licensing` holds; the
  private key and the signing tool are not part of this repository. Nothing
  here is hidden from the operator: the payload is readable by anyone, and
  the licence — not obscurity — is what forbids changing the key or the
  check.
  """

  # Pipeline schedules became triggers (2026-11-16).
  @renamed_features %{"pipeline_schedules" => "pipeline_triggers"}

  @enforce_keys [:id, :name, :issued, :expires, :features]
  defstruct [:id, :name, :issued, :expires, :features]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          issued: Date.t() | nil,
          expires: Date.t(),
          features: [String.t()] | nil
        }

  @type parse_error ::
          :bad_prefix
          | :bad_encoding
          | :too_short
          | :bad_signature
          | {:bad_payload, String.t()}

  @type state :: :valid | :expiring | :grace | :expired

  @prefix "RPL1-"
  @signature_bytes 64
  @grace_days 14
  @expiring_days 30

  @doc "Days a key keeps licensing features after `expires`."
  @spec grace_days() :: pos_integer()
  def grace_days, do: @grace_days

  @doc "Days before `expires` at which `state/2` starts reporting `:expiring`."
  @spec expiring_days() :: pos_integer()
  def expiring_days, do: @expiring_days

  @doc """
  Parses and verifies a key against `public_key` (32 raw Ed25519 bytes).

  Verification runs before the payload is decoded, so a payload is only ever
  inspected once it is known to be ours. Every failure is a distinct reason
  because the operator seeing "invalid" needs to know whether they pasted
  half a key, an old-format key, or one signed by someone else.
  """
  @spec parse(String.t(), binary()) :: {:ok, t()} | {:error, parse_error()}
  def parse(token, public_key) when is_binary(token) and is_binary(public_key) do
    with {:ok, body} <- strip_prefix(String.trim(token)),
         {:ok, blob} <- decode(body),
         {:ok, payload, signature} <- split(blob),
         :ok <- verify(payload, signature, public_key),
         {:ok, fields} <- decode_payload(payload) do
      build(fields)
    end
  end

  @doc """
  Where the key stands on `today`. `:valid` until `expiring_days/0` before
  `expires`, `:expiring` from then until the expiry date, `:grace` for
  `grace_days/0` after it, and `:expired` beyond that.
  """
  @spec state(t(), Date.t()) :: state()
  def state(%__MODULE__{expires: expires}, today) do
    days_left = Date.diff(expires, today)

    cond do
      days_left < -@grace_days -> :expired
      days_left < 0 -> :grace
      days_left <= @expiring_days -> :expiring
      true -> :valid
    end
  end

  @doc "True while the key still licenses features on `today` (valid, expiring or in grace)."
  @spec active?(t(), Date.t()) :: boolean()
  def active?(%__MODULE__{} = license, today), do: state(license, today) != :expired

  @doc "Signed days from `today` to `expires`; negative once past it."
  @spec days_left(t(), Date.t()) :: integer()
  def days_left(%__MODULE__{expires: expires}, today), do: Date.diff(expires, today)

  @doc """
  Days of grace still to come on `today`, counting today. The day after
  `expires` has `grace_days/0` left and the last day of grace has 1; the
  three surfaces that say "N more days" all read this so they cannot
  disagree. Zero outside the grace period.
  """
  @spec grace_days_left(t(), Date.t()) :: non_neg_integer()
  def grace_days_left(%__MODULE__{} = license, today) do
    case state(license, today) do
      :grace -> @grace_days + days_left(license, today) + 1
      _ -> 0
    end
  end

  @doc "True when the key licenses every feature rather than a listed subset."
  @spec full?(t()) :: boolean()
  def full?(%__MODULE__{features: nil}), do: true
  def full?(%__MODULE__{}), do: false

  @doc "True when a subset key names `feature`. Always false for a full key; use `full?/1` for those."
  @spec grants?(t(), atom()) :: boolean()
  def grants?(%__MODULE__{features: nil}, _feature), do: false
  def grants?(%__MODULE__{features: features}, feature), do: Atom.to_string(feature) in features

  defp strip_prefix(@prefix <> body), do: {:ok, body}
  defp strip_prefix(_), do: {:error, :bad_prefix}

  defp decode(body) do
    case Base.url_decode64(body, padding: false) do
      {:ok, blob} -> {:ok, blob}
      :error -> {:error, :bad_encoding}
    end
  end

  defp split(blob) when byte_size(blob) <= @signature_bytes, do: {:error, :too_short}

  defp split(blob) do
    payload_size = byte_size(blob) - @signature_bytes
    <<payload::binary-size(^payload_size), signature::binary-size(@signature_bytes)>> = blob
    {:ok, payload, signature}
  end

  defp verify(payload, signature, public_key) do
    if :crypto.verify(:eddsa, :none, payload, signature, [public_key, :ed25519]),
      do: :ok,
      else: {:error, :bad_signature}
  end

  defp decode_payload(payload) do
    case Jason.decode(payload) do
      {:ok, %{} = fields} -> {:ok, fields}
      {:ok, _} -> {:error, {:bad_payload, "payload is not an object"}}
      {:error, %Jason.DecodeError{} = e} -> {:error, {:bad_payload, Exception.message(e)}}
    end
  end

  defp build(%{"v" => 1} = fields) do
    with {:ok, id} <- string_field(fields, "id"),
         {:ok, name} <- string_field(fields, "name"),
         {:ok, expires} <- date_field(fields, "expires"),
         {:ok, issued} <- optional_date_field(fields, "issued"),
         {:ok, features} <- optional_features(fields) do
      {:ok, %__MODULE__{id: id, name: name, issued: issued, expires: expires, features: features}}
    end
  end

  defp build(%{"v" => v}),
    do: {:error, {:bad_payload, "unsupported payload version #{inspect(v)}"}}

  defp build(_), do: {:error, {:bad_payload, "missing payload version"}}

  defp string_field(fields, key) do
    case fields do
      %{^key => value} when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:bad_payload, "missing or empty #{key}"}}
    end
  end

  defp date_field(fields, key) do
    with {:ok, value} <- string_field(fields, key),
         {:ok, date} <- Date.from_iso8601(value) do
      {:ok, date}
    else
      {:error, {:bad_payload, _} = e} -> {:error, e}
      {:error, _} -> {:error, {:bad_payload, "#{key} is not an ISO date"}}
    end
  end

  defp optional_date_field(fields, key) do
    case fields do
      %{^key => nil} -> {:ok, nil}
      %{^key => _} -> date_field(fields, key)
      _ -> {:ok, nil}
    end
  end

  @doc """
  Features renamed since keys were first issued, old name to new: a key's
  `features` list is read with these applied.
  """
  @spec renamed_features() :: %{String.t() => String.t()}
  def renamed_features, do: @renamed_features

  defp optional_features(fields) do
    case fields do
      %{"features" => nil} ->
        {:ok, nil}

      %{"features" => list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: {:ok, Enum.map(list, &Map.get(@renamed_features, &1, &1))},
          else: {:error, {:bad_payload, "features must be a list of strings"}}

      %{"features" => _} ->
        {:error, {:bad_payload, "features must be a list of strings"}}

      _ ->
        {:ok, nil}
    end
  end
end
