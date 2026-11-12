defmodule AlterneraProxy.Search.Fields.PipelineExecution do
  @moduledoc """
  The advanced-search field catalogue for `AlterneraProxy.Pipelines.PipelineExecution`.

  The ids take equality and a text fragment, as every id field does. The two
  URLs are matched the way an exchange's URL is: `contains` reads the path
  alone (everything before `?`), and `eq` compares the URL with the values of
  masked query params blanked (`MaskedSearch.ash_url/2`), so neither matches
  a value the row shows masked. The durations are stored in microseconds and
  labelled in milliseconds, like the HTTP catalogue's: Processing Time is
  `step_time_us`, this pipeline's own steps, and Engine Time is
  `execution_time_us`, the whole cascade's window, alike on every pipeline
  of one exchange. `response_time_us`
  and `status_code` are the exchange's, copied onto the row when it is
  written; a row written before that has neither and matches no comparison.
  So are its caller and usage plan (`Proxy.RecordedCaller`), matched as the
  HTTP catalogue matches them (`Search.CallerConditions`). Called by a step
  is the row of a pipeline a Call step, For each or Script ran
  (`PipelineExecution`'s `called` calculation), not one the request matched.
  """
  @behaviour AlterneraProxy.Search.FieldCatalogue

  import Ash.Query, only: [filter: 2]

  require Ash.Expr
  require Logger

  alias AlterneraProxy.MaskedSearch
  alias AlterneraProxy.Search.CallerConditions
  alias AlterneraProxy.Search.FieldOps
  alias AlterneraProxy.Search.QueryBuilder

  @uuid_fields ~w(id pipeline_id exchange_id usage_plan_id)
  @url_fields ~w(original_url transformed_url)
  @millisecond_fields ~w(step_time_us execution_time_us response_time_us)

  @supported_fields %{
    "id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Execution ID"
    },
    "pipeline_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Pipeline ID"
    },
    "pipeline_revision" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte, :in, :not_in],
      label: "Revision"
    },
    "exchange_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "HTTP Exchange ID"
    },
    "method" => %{
      type: :enum,
      operators: [:eq, :not_eq, :in, :not_in],
      values: ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
      label: "Method"
    },
    "original_url" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "URL"
    },
    "transformed_url" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "Transformed URL"
    },
    "status_code" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte, :in, :not_in],
      label: "Status Code"
    },
    "success" => %{
      type: :boolean,
      operators: [:eq, :not_eq],
      label: "Succeeded"
    },
    "conditions_matched" => %{
      type: :boolean,
      operators: [:eq, :not_eq],
      label: "Conditions Matched"
    },
    "called" => %{
      type: :boolean,
      operators: [:eq, :not_eq],
      label: "Called by a step"
    },
    "step_time_us" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
      label: "Processing Time (ms)"
    },
    "execution_time_us" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
      label: "Engine Time (ms)"
    },
    "response_time_us" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
      label: "Response Time (ms)"
    },
    "reductions" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
      label: "Reductions"
    },
    "error_message" => %{
      type: :text,
      operators: [:contains, :not_contains],
      label: "Error Message"
    },
    "caller" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Caller"
    },
    "usage_plan" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Usage Plan"
    },
    "usage_plan_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Usage Plan ID"
    }
  }

  @impl true
  def default_field, do: "original_url"

  @impl true
  def supported_fields, do: @supported_fields

  @impl true
  def valid_field?(field), do: is_map_key(@supported_fields, field)

  @impl true
  def apply_condition(query, field, operator, value, negate) when field in @uuid_fields,
    do: FieldOps.apply_uuid_field(query, String.to_existing_atom(field), operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in @url_fields and operator in ["contains", "not_contains"] do
    matches = FieldOps.url_path_condition(Ash.Expr.ref(String.to_existing_atom(field)), value)

    if FieldOps.negated?(operator, negate),
      do: filter(query, not (^matches)),
      else: filter(query, ^matches)
  end

  def apply_condition(query, field, operator, value, negate)
      when field in @url_fields and operator in ["eq", "not_eq"] do
    column = Ash.Expr.ref(String.to_existing_atom(field))
    url = MaskedSearch.ash_url(QueryBuilder.masked_config(query), column)

    if FieldOps.negated?(operator, negate),
      do: filter(query, is_nil(^url) or ^url != ^value),
      else: filter(query, ^url == ^value)
  end

  def apply_condition(query, "method", operator, value, negate),
    do: FieldOps.apply_enum_field(query, :method, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in ["pipeline_revision", "status_code"],
      do:
        FieldOps.apply_numeric_field(
          query,
          String.to_existing_atom(field),
          operator,
          value,
          negate
        )

  def apply_condition(query, field, operator, value, negate)
      when field in ["success", "conditions_matched", "called"],
      do:
        FieldOps.apply_boolean_field(
          query,
          String.to_existing_atom(field),
          operator,
          value,
          negate
        )

  def apply_condition(query, field, operator, value, _negate)
      when field in @millisecond_fields,
      do:
        FieldOps.apply_numeric_comparison(
          query,
          String.to_existing_atom(field),
          operator,
          milliseconds_to_us(value)
        )

  def apply_condition(query, "reductions", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :reductions, operator, value)

  def apply_condition(query, "error_message", operator, value, negate),
    do: FieldOps.apply_string_field(query, :error_message, operator, value, negate)

  def apply_condition(query, "caller", operator, value, negate),
    do: CallerConditions.apply_caller(query, operator, value, negate)

  def apply_condition(query, "usage_plan", operator, value, negate),
    do: CallerConditions.apply_usage_plan(query, operator, value, negate)

  def apply_condition(query, field, operator, _value, _negate) do
    Logger.warning(
      "[Search] Unsupported pipeline execution condition #{field} #{operator}, ignored"
    )

    query
  end

  @doc "A number of milliseconds as microseconds, for the duration fields and filters."
  @spec milliseconds_to_us(integer() | float() | String.t()) :: integer()
  def milliseconds_to_us(value) when is_integer(value), do: value * 1000
  def milliseconds_to_us(value) when is_float(value), do: round(value * 1000)

  def milliseconds_to_us(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {ms, ""} -> round(ms * 1000)
      _ -> raise ArgumentError, "expected a number of milliseconds, got: #{inspect(value)}"
    end
  end
end
