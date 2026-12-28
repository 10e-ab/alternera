defmodule Alternera.Testing.Simulation.Rows do
  @moduledoc """
  The rows of a simulation's two lists, as they are stored: string-keyed
  maps, checked whenever they are saved.

  A **send row** (`send_rows`) is of one of two kinds. With no `"kind"`, or
  `"saved"`, it sends one saved request at a steady rate:

    * `"id"` names the row in a run's result
    * `"saved_request_id"`
    * `"rate"` requests per `"per"` (`"second"`, `"minute"` or `"hour"`)
    * `"volume"` a number the rate is multiplied by; 0 sends nothing
    * `"pipeline_id"` the private pipeline that prepares each request, or nil

  With `"kind"` `"recorded"` it names requests of the recorded window, and
  the first such row that matches a recorded request decides how it is sent:

    * `"id"`, `"host_pattern"` (nil for any host) and `"conditions"`, as an
      answer rule's
    * `"volume"` how many times each request is sent: 3.5 sends every
      request three times and every other one a fourth time; 0 sends none
    * `"pipeline_id"` as above

  An **answer rule** (`answer_rules`) says what answers the calls it
  matches:

    * `"id"`, `"host_pattern"` (nil for any host) and `"conditions"`
      (`Alternera.Matching`), which may not read the body: the rule is
      settled before the body is read
    * `"answer"`: `"mock"`, with `"mock_ids"`, `"real"`, or `"recorded"`,
      the answer the call got in the recorded window
    * `"time_factor"` for `"recorded"`: the recorded response time is
      multiplied by it; nil is 1, and 0 answers at once
    * `"pipeline_id"` for `"real"`: the private pipeline that prepares each
      call just before it goes out, or nil
    * `"allow_writes"` for `"real"`: whether a POST, PUT, PATCH or DELETE
      may go out
  """

  use Ash.Resource.Validation

  alias Alternera.HostPattern
  alias Alternera.Matching.Conditions
  alias Alternera.Pipelines.Condition

  @max_rows 100
  @max_volume 10_000
  @max_rate 100_000
  @max_time_factor 100
  @body_types Conditions.body_types()
  @needs_value ~w(url path host port client_ip client client_group client_scope)
  @per %{"second" => 1, "minute" => 60, "hour" => 3600}

  @impl true
  def init(opts) do
    if opts[:field] in [:send_rows, :answer_rules],
      do: {:ok, opts},
      else: {:error, "field must be :send_rows or :answer_rules"}
  end

  @impl true
  def validate(changeset, opts, _context) do
    field = opts[:field]
    rows = Ash.Changeset.get_attribute(changeset, field) || []

    case check(field, rows) do
      :ok -> :ok
      {:error, message} -> {:error, field: field, message: message}
    end
  end

  @doc "Requests a second of a send row that sends a saved request: its rate times its Volume."
  @spec per_second(map()) :: float()
  def per_second(%{"rate" => rate, "per" => per, "volume" => volume}),
    do: rate * volume / Map.fetch!(@per, per)

  # A row of recorded requests has no rate of its own: the window gives it.
  def per_second(_recorded), do: 0.0

  @doc "Whether `rows` can be stored in `field`."
  @spec check(:send_rows | :answer_rules, [map()]) :: :ok | {:error, String.t()}
  def check(_field, rows) when length(rows) > @max_rows,
    do: {:error, "holds at most #{@max_rows} rows"}

  def check(field, rows) do
    with :ok <- each(rows, &row(field, &1)), do: unique_ids(rows)
  end

  defp each(rows, check) do
    rows
    |> Enum.with_index(1)
    |> Enum.find_value(:ok, fn {row, number} ->
      case check.(row) do
        :ok -> nil
        {:error, message} -> {:error, "row #{number}: #{message}"}
      end
    end)
  end

  defp unique_ids(rows) do
    ids = Enum.map(rows, & &1["id"])
    if ids == Enum.uniq(ids), do: :ok, else: {:error, "two rows have the same id"}
  end

  @doc "Whether a send row names recorded requests rather than a saved one."
  @spec recorded?(map()) :: boolean()
  def recorded?(row), do: row["kind"] == "recorded"

  defp row(:send_rows, %{"kind" => "recorded"} = row) do
    first_error(
      [
        {id?(row["id"]) and row["id"] != "rest", "needs an id"},
        {number?(row["volume"], @max_volume),
         "the volume must be a number from 0 to #{@max_volume}"},
        {optional_uuid?(row["pipeline_id"]), "the pipeline is not an id"}
      ] ++ match_checks(row)
    )
  end

  defp row(:send_rows, %{"kind" => kind}) when kind not in [nil, "saved"],
    do: {:error, "the kind must be saved or recorded"}

  defp row(:send_rows, row) do
    first_error([
      {id?(row["id"]), "needs an id"},
      {uuid?(row["saved_request_id"]), "needs a saved request"},
      {number?(row["rate"], @max_rate) and row["rate"] > 0,
       "the rate must be above 0 and at most #{@max_rate}"},
      {Map.has_key?(@per, row["per"]), "the rate must be per second, minute or hour"},
      {number?(row["volume"], @max_volume),
       "the volume must be a number from 0 to #{@max_volume}"},
      {optional_uuid?(row["pipeline_id"]), "the pipeline is not an id"}
    ])
  end

  defp row(:answer_rules, row) do
    first_error(
      [{id?(row["id"]) and row["id"] != "rest", "needs an id"}] ++
        match_checks(row) ++
        [
          {row["answer"] in ["mock", "real", "recorded"],
           "the answer must be mock, real or recorded"},
          {uuids?(row["mock_ids"] || []), "the mocks are not ids"},
          {row["answer"] != "mock" or row["mock_ids"] not in [nil, []], "needs a mock"},
          {optional_uuid?(row["pipeline_id"]), "the pipeline is not an id"},
          {row["allow_writes"] in [nil, true, false], "allow_writes must be true or false"},
          {is_nil(row["time_factor"]) or number?(row["time_factor"], @max_time_factor),
           "the response time must be multiplied by a number from 0 to #{@max_time_factor}"}
        ]
    )
  end

  # The host and conditions of a row that matches requests.
  defp match_checks(row) do
    [
      {HostPattern.validate_match_host(row["host_pattern"]) == :ok, "the host is not a pattern"},
      {conditions?(row["conditions"]), "the conditions are not readable"},
      {not body_conditions?(row["conditions"]), "a rule cannot have a condition on the body"},
      {not conditions?(row["conditions"]) or matchable?(row["conditions"]),
       "a condition is not finished, or can never hold"}
    ]
  end

  defp first_error(checks),
    do:
      Enum.find_value(checks, :ok, fn {ok?, message} ->
        if ok?, do: nil, else: {:error, message}
      end)

  defp id?(id), do: is_binary(id) and byte_size(id) in 1..64
  defp uuid?(id), do: is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id))
  defp optional_uuid?(id), do: is_nil(id) or uuid?(id)
  defp uuids?(ids), do: is_list(ids) and Enum.all?(ids, &uuid?/1)
  defp number?(value, max), do: is_number(value) and value >= 0 and value <= max

  defp conditions?(nil), do: true
  defp conditions?(conditions) when is_map(conditions), do: conditions?(Map.values(conditions))

  defp conditions?(conditions) when is_list(conditions),
    do: Enum.all?(conditions, &condition?/1)

  defp conditions?(_other), do: false

  # Of the kinds `Matching` compares: it raises on others, for every request.
  defp condition?(%{"type" => type} = condition) when is_binary(type) do
    Enum.all?(~w(operator pattern name key field), &optional_text?(condition[&1])) and
      condition_value?(type, condition["value"])
  end

  defp condition?(_other), do: false

  defp condition_value?("method", [_ | _] = methods), do: Enum.all?(methods, &is_binary/1)

  defp condition_value?(type, value) when type in ["method", "protocol", "scheme"],
    do: is_binary(value)

  defp condition_value?("port", value), do: is_integer(value) or is_binary(value)
  defp condition_value?("boolean", value), do: is_boolean(value) or is_binary(value)
  defp condition_value?(_type, value), do: optional_text?(value)

  defp optional_text?(value), do: is_nil(value) or is_binary(value)

  defp body_conditions?(conditions) when is_map(conditions),
    do: body_conditions?(Map.values(conditions))

  defp body_conditions?(conditions) when is_list(conditions),
    do: Enum.any?(conditions, &match?(%{"type" => type} when type in @body_types, &1))

  # None, or none that can be read, which `conditions?/1` says.
  defp body_conditions?(_other), do: false

  defp matchable?(conditions) when is_map(conditions), do: matchable?(Map.values(conditions))

  defp matchable?(conditions) when is_list(conditions),
    do: Enum.all?(conditions, &(is_map(&1) and condition_error(&1) == nil))

  defp matchable?(_none), do: true

  @doc """
  Why a readable condition of a rule would match no request whatever it was
  sent, to be read after the condition's name ("needs a value"), or nil.
  """
  @spec condition_error(map()) :: String.t() | nil
  def condition_error(%{"type" => type} = condition) do
    cond do
      type in ["header", "headers"] and blank?(Conditions.field_name(condition, :header)) ->
        "needs a name"

      type == "query" and blank?(Conditions.field_name(condition, :query)) ->
        "needs a name"

      type in @needs_value and condition["operator"] != "exists" and
        blank?(condition["pattern"]) and blank?(condition["value"]) ->
        "needs a value"

      type == "key_exchange" and Conditions.key_exchange_field(condition) == "upstream" ->
        "cannot be about the upstream connection: the rule is chosen before it is made"

      true ->
        pattern_error(condition) || changeset_error(condition)
    end
  end

  defp blank?(text), do: text in [nil, ""] or (is_binary(text) and String.trim(text) == "")

  defp pattern_error(%{"operator" => "regex"} = condition) do
    case Regex.compile(first_text(condition)) do
      {:ok, _regex} -> nil
      {:error, {reason, _at}} -> "has a pattern that cannot be read: #{reason}"
    end
  end

  defp pattern_error(_condition), do: nil

  # A header or query condition's `pattern` is its name, its value the regex.
  defp first_text(%{"type" => type} = condition) when type in ["header", "headers", "query"],
    do: condition["value"] || ""

  defp first_text(condition), do: condition["pattern"] || condition["value"] || ""

  # As a pipeline's conditions are checked when it is saved, where a boolean is
  # text.
  defp changeset_error(%{"value" => value} = condition) when is_boolean(value),
    do: changeset_error(%{condition | "value" => to_string(value)})

  defp changeset_error(condition) do
    case Condition.changeset(%Condition{}, condition).errors do
      [] -> nil
      [{field, {message, _opts}} | _rest] -> "is not right: its #{field} #{message}"
    end
  end
end
