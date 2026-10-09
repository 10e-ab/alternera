defmodule ReactiveProxy.Pipelines.StepVars do
  @moduledoc """
  The variables a step leaves (`vars` on its outcome, `Pipelines.Runner`)
  as they are recorded and as they are shown.

  A variable is named like a header and treated like one: the tenant's
  header redaction (`ReactiveProxy.DataRedactor`) applies to its name when
  the pipeline execution is recorded (`redact_summary/2`), and its header
  masking when it is shown (`shown/3`), the whole value either way, not
  fields inside it.
  """

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.DataRedactor

  @phases [:response, :request_body, :response_body]

  @doc """
  An execution summary with the variables of every step entry, and of each
  later phase's entry under it, redacted for `tenant_id`.
  """
  @spec redact_summary(map(), String.t() | nil) :: map()
  def redact_summary(%{steps: steps} = summary, tenant_id) when is_list(steps),
    do: %{summary | steps: Enum.map(steps, &redact_entry(&1, tenant_id))}

  def redact_summary(summary, _tenant_id), do: summary

  # A call step's entry holds the called pipeline's entries (`calls`), and a
  # later phase's entry may too: their variables are redacted alike.
  defp redact_entry(%{} = entry, tenant_id) do
    entry = entry |> redact_vars(tenant_id) |> redact_calls(tenant_id)

    Enum.reduce(@phases, entry, fn phase, acc ->
      case Map.get(acc, phase) do
        %{} = phase_entry ->
          Map.put(acc, phase, phase_entry |> redact_vars(tenant_id) |> redact_calls(tenant_id))

        _ ->
          acc
      end
    end)
  end

  defp redact_entry(entry, _tenant_id), do: entry

  defp redact_calls(%{calls: calls} = entry, tenant_id) when is_list(calls),
    do: %{entry | calls: Enum.map(calls, &redact_entry(&1, tenant_id))}

  defp redact_calls(entry, _tenant_id), do: entry

  defp redact_vars(%{vars: %{} = vars} = entry, tenant_id),
    do: %{entry | vars: DataRedactor.redact_headers(vars, tenant_id)}

  defp redact_vars(entry, _tenant_id), do: entry

  @doc """
  Variables as a viewer is shown them: each value as text (a string as it
  is, any other value as JSON), redacted by `tenant_id` and masked under
  `scope` (`DataMasker.shown_headers/3`).
  """
  @spec shown(map() | nil, String.t() | nil, :unmasked | String.t()) :: %{
          String.t() => String.t()
        }
  def shown(nil, _tenant_id, _scope), do: %{}

  def shown(vars, tenant_id, scope) when is_map(vars) do
    vars
    |> Map.new(fn {name, value} -> {to_string(name), text(value)} end)
    |> DataMasker.shown_headers(tenant_id, scope)
  end

  # The variable floor (`Location.max_var_bytes/0`): a value any tenant may
  # hold is recorded whole; only a body-sized one is cut. Decided 2026-10-09.
  @recorded_bytes 65_536

  @doc "The most bytes of a variable's text an execution record keeps."
  @spec recorded_bytes() :: pos_integer()
  def recorded_bytes, do: @recorded_bytes

  @doc """
  The variables as an execution record keeps them: a value whose text (a
  string as it is, any other value as JSON) is over `recorded_bytes/0` is
  replaced by `%{"$cut" => true, "bytes" => size, "head" => first bytes}`,
  the head cut on a character boundary. A variable may hold a body
  (as large as the tenant's `body_inspect_max_bytes`), and the summary
  copies the variables after every step that wrote, so the record would
  otherwise hold the body once per step. String keys, so the stored and
  the in-memory copy read alike.
  """
  @spec cut(map()) :: map()
  def cut(vars) when is_map(vars),
    do: Map.new(vars, fn {name, value} -> {name, cut_value(value)} end)

  defp cut_value(%{"$cut" => true} = cut), do: cut

  defp cut_value(value) do
    text = text(value)

    if byte_size(text) > @recorded_bytes,
      do: %{"$cut" => true, "bytes" => byte_size(text), "head" => head(text, @recorded_bytes)},
      else: value
  end

  # The longest prefix of at most `bytes` bytes that is valid UTF-8.
  defp head(text, bytes) do
    prefix = binary_part(text, 0, bytes)

    if String.valid?(prefix) or bytes == 0,
      do: prefix,
      else: head(text, bytes - 1)
  end

  defp text(%{"$cut" => true, "bytes" => bytes, "head" => head}),
    do: head <> "… (cut, #{bytes} bytes)"

  defp text(value) when is_binary(value), do: value

  defp text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _reason} -> inspect(value)
    end
  end
end
