defmodule AlterneraWeb.Live.Shared.TestExecutionView do
  @moduledoc """
  A test execution as its details show it
  (`AlterneraWeb.Components.TestExecutionDetails.execution_details/1`),
  for the two places that show it: the tests list's Execution Details modal
  (`AlterneraWeb.Tests.TestsListTab`, its failure review included) and
  the Workbench's test execution item
  (`AlterneraWeb.Workbench.TestExecutionItem`).

  What is here works on data and answers with what changed and what to
  say; each caller keeps it in its own assigns and says it its own way (the
  tab through its page, the item with a toast). Nothing here knows about
  the failure review, which only the tab has.

    * `load/3` reads an execution as the viewer in the tenant.
    * `assertion_states/2` re-checks the failed assertions against the
      test as it is now.
    * The assertion actions, `accept_value/5`, `accept_operator/5`,
      `enable_normalize_json/4`, `ignore_fields/5` and `ignore_globally/5`,
      write through `Alternera.Testing.Review` (built from the test as
      it is now, not the copy the details opened with) and answer
      `{:ok, …}` or `{:error, message}` with the failure already logged.
    * `body_event/5` answers the body pane's Raw, Prettify and nested-JSON
      controls from the recorded response, nothing read again.
  """

  require Logger

  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.TenantRole
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.Assertions.Evaluator
  alias Alternera.Testing.Assertions.IgnoreFields
  alias Alternera.Testing.AssertionSchemas
  alias Alternera.Testing.Review
  alias Alternera.Testing.Review.Assertions, as: ReviewAssertions
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Components.TestExecutionComponents
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers

  @doc """
  The last `limit` executions of test `test_id`, newest first and however
  old, as `user` in `tenant_id`, with their exchanges and test. Read by the
  tests list's Recent Executions and the test editor's Executions tab;
  `{:error, error}` is the caller's to log.
  """
  @spec recent(term(), term(), String.t() | nil, pos_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def recent(test_id, user, tenant_id, limit) do
    TestExecution
    |> TrafficQuery.all_history("the last executions of one test, however old")
    |> Ash.Query.for_read(:read, %{}, actor: user, tenant: tenant_id)
    |> Ash.Query.filter(test_id == ^test_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.Query.load([:http_exchange, :test])
    |> Ash.read()
  end

  @doc """
  A page of test `test_id`'s executions between two moments, newest first,
  with one row over when there is a next page: the columns the test editor's
  Executions tab shows, bounded on the UUIDv7 id so the read prunes the
  partitions. `{:error, error}` is the caller's to log.
  """
  @spec in_window(term(), term(), String.t() | nil, {DateTime.t(), DateTime.t()}, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def in_window(test_id, user, tenant_id, bounds, opts) do
    {from_id, to_id} = DatetimeHelpers.id_bounds(bounds)
    limit = Keyword.fetch!(opts, :limit)

    TestExecution
    |> Ash.Query.for_read(:read, %{}, actor: user, tenant: tenant_id)
    |> Ash.Query.filter(test_id == ^test_id and id >= ^from_id and id <= ^to_id)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.select([
      :id,
      :inserted_at,
      :execution_type,
      :execution_result,
      :triggered_by,
      :matching_duration_us,
      :execution_duration_us,
      :assertion_results,
      :failure_reason,
      # The response delay, queue wait and over-limit refusal a row shows.
      :matched_conditions
    ])
    |> Ash.Query.offset(Keyword.fetch!(opts, :offset))
    |> Ash.Query.limit(limit)
    |> Ash.read(timeout: Keyword.fetch!(opts, :timeout))
  end

  @doc """
  Reads execution `execution_id` as `user` in `tenant_id`, with its test,
  the test's name and type, and its assertion results enriched
  (`AssertionHelpers.enrich_assertion_results/1`). `{:error, error}` for
  one of another tenant, one the user may not read or a malformed id; the
  caller logs it.
  """
  @spec load(term(), term(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def load(execution_id, user, tenant_id) do
    case Ash.get(TestExecution, execution_id,
           load: [:test_name, :test_type, :test],
           actor: user,
           tenant: tenant_id
         ) do
      {:ok, execution} -> {:ok, AssertionHelpers.enrich_assertion_results(execution)}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Whether `user` administers `tenant_id`: the licensed super admin, or a
  tenant admin (without the super_admin_bypass gate the flag alone grants
  nothing, `Policies.SuperAdminCheck`). It shows the "Ignore for all tests"
  buttons; the write is checked by the Tenant's policy.
  """
  @spec tenant_admin?(term(), String.t() | nil) :: boolean()
  def tenant_admin?(user, tenant_id) do
    SuperAdminCheck.user?(user) or TenantRole.tenant_admin?(user, tenant_id)
  end

  @doc "The test behind an execution, when it is loaded and still exists."
  @spec execution_test(map() | nil) :: Test.t() | nil
  def execution_test(%{test: %Test{} = test}), do: test
  def execution_test(_execution), do: nil

  @doc "`execution` pointed at the saved `test`, so a second edit builds on the first."
  @spec put_test(map(), Test.t()) :: map()
  def put_test(execution, test), do: %{execution | test: test}

  @doc """
  Re-runs each failed assertion's CURRENT config against the value that was
  actually observed, so the details can say whether the condition passes
  now: assertion id => `:passing`, `:failing` or `:unknown`. Types whose
  observed value cannot be reconstructed from the execution record, and
  values redacted before they were stored, stay `:unknown` and fall back to
  the accepted marker.

  `globals` are the tenant-wide ignore paths. They change what an assertion
  compares without touching the test, so the re-check has to see them or a
  "globally ignore" click would leave the row saying "still fails" against a
  rule that is no longer in force.
  """
  @spec assertion_states(map() | nil, [String.t()]) :: %{optional(String.t()) => atom()}
  def assertion_states(execution, globals \\ [])

  def assertion_states(nil, _globals), do: %{}

  def assertion_states(execution, globals) do
    case execution_test(execution) do
      nil ->
        %{}

      test ->
        execution
        |> ReviewAssertions.result_list()
        |> Enum.reject(&(&1["passed"] == true or &1[:passed] == true))
        |> Enum.reduce(%{}, fn item, acc ->
          id = item["assertion_id"] || item[:assertion_id]
          actual = item["actual"] || item[:actual]

          if id do
            Map.put(acc, id, assertion_state(test, id, actual, globals))
          else
            acc
          end
        end)
    end
  end

  # A json_schema assertion's registry schemas are read as they are now
  # (`AssertionSchemas`), as the re-check asks whether it holds now.
  defp assertion_state(test, id, actual, globals) do
    with false <- TestDisplayMasking.redacted_actual?(actual),
         config when is_map(config) <- AssertionHelpers.find_assertion_by_id(test.assertions, id),
         config =
           config
           |> IgnoreFields.apply_global(globals)
           |> AssertionSchemas.resolve(Map.get(test, :tenant_id), :newest),
         {:ok, request, response} <- synthetic_exchange(config, actual) do
      case Evaluator.evaluate_single_assertion(config, request, response) do
        {:ok, _details} -> :passing
        {:error, _details} -> :failing
      end
    else
      _ -> :unknown
    end
  end

  # Only the observed value is available, so the request/response pair handed
  # to the evaluator is the smallest one that assertion type reads. Request
  # assertions read the REQUEST — handing them an empty one would fail every
  # body check regardless of what was seen.
  # A request that carried no body is a real, re-checkable state (`is_empty`
  # passes) — but a value `body_string/1` cannot render is NOT: reporting it
  # as an empty body would answer "passes now" for something never evaluated.
  defp synthetic_exchange(%{"type" => "request_body"}, nil), do: {:ok, %{body: nil}, %{}}

  defp synthetic_exchange(%{"type" => "request_body"}, actual) do
    case body_string(actual) do
      nil -> :unsupported
      body -> {:ok, %{body: body}, %{}}
    end
  end

  defp synthetic_exchange(%{"type" => "response_body"}, actual) when not is_nil(actual) do
    case body_string(actual) do
      nil -> :unsupported
      body -> {:ok, %{}, %{response_text_body: body}}
    end
  end

  defp synthetic_exchange(%{"type" => "status_code"}, actual) when is_integer(actual),
    do: {:ok, %{}, %{status: actual}}

  defp synthetic_exchange(%{"type" => "status_code"}, actual) when is_binary(actual) do
    case Integer.parse(actual) do
      {status, ""} -> {:ok, %{}, %{status: status}}
      _ -> :unsupported
    end
  end

  defp synthetic_exchange(%{"type" => "response_header", "header_name" => name}, actual)
       when is_binary(name) and is_binary(actual),
       do: {:ok, %{}, %{headers: %{name => actual}}}

  defp synthetic_exchange(_config, _actual), do: :unsupported

  defp body_string(nil), do: nil
  defp body_string(actual) when is_binary(actual), do: actual

  defp body_string(actual) do
    case Jason.encode(actual) do
      {:ok, encoded} -> encoded
      {:error, _} -> nil
    end
  end

  # ---- Assertion actions -----------------------------------------------------

  @doc """
  "Update assertion to match actual": the assertion takes the value the
  execution observed. The value is read from the execution, not from the
  page (`actual`): the page is sent it masked, and what is accepted is what
  was seen. A value that was redacted before it was stored is refused.
  `opts` are `Testing.Review`'s (`actor`, `tenant`, `context`).
  `{:ok, updated_test, message}` or `{:error, message}`.
  """
  @spec accept_value(map(), String.t(), term(), keyword(), String.t()) ::
          {:ok, Test.t(), String.t()} | {:error, String.t()}
  def accept_value(execution, assertion_id, actual, opts, log_prefix) do
    observed = TestDisplayMasking.observed_actual(execution, assertion_id, actual)

    with {:ok, test} <- fetch_test(execution, "update assertion", log_prefix),
         :ok <- not_redacted(observed, assertion_id, log_prefix) do
      parsed_actual = AssertionHelpers.accepted_assertion_value(observed)

      test.id
      |> Review.edit_assertions(
        &AssertionHelpers.update_assertion_value(&1, assertion_id, parsed_actual),
        opts
      )
      |> edited("Assertion updated to match actual value", log_prefix)
    end
  end

  @doc """
  An emptiness assertion has no value to copy: accepting it means asserting
  what the request actually did, the opposite `operator`.
  """
  @spec accept_operator(map(), String.t(), String.t(), keyword(), String.t()) ::
          {:ok, Test.t(), String.t()} | {:error, String.t()}
  def accept_operator(execution, assertion_id, operator, opts, log_prefix) do
    with {:ok, test} <- fetch_test(execution, "update assertion operator", log_prefix) do
      test.id
      |> Review.edit_assertions(
        &AssertionHelpers.update_assertion_operator(&1, assertion_id, operator),
        opts
      )
      |> edited("Assertion updated to #{operator}", log_prefix)
    end
  end

  @doc "\"Enable JSON normalization\" on an assertion that failed on formatting alone."
  @spec enable_normalize_json(map(), String.t(), keyword(), String.t()) ::
          {:ok, Test.t(), String.t()} | {:error, String.t()}
  def enable_normalize_json(execution, assertion_id, opts, log_prefix) do
    with {:ok, test} <- fetch_test(execution, "enable normalize_json", log_prefix) do
      test.id
      |> Review.edit_assertions(
        &AssertionHelpers.enable_normalize_json_on_assertion(&1, assertion_id),
        opts
      )
      |> edited("JSON normalization enabled on assertion", log_prefix)
    end
  end

  @doc """
  Stops comparing the JSON paths in `path` (comma-separated, so one chip and
  "Ignore all" share it) on one body assertion, appended to what it already
  ignores. It does not settle the assertion: the caller re-checks it
  (`assertion_states/2`) against the saved test.
  """
  @spec ignore_fields(map(), String.t(), String.t(), keyword(), String.t()) ::
          {:ok, Test.t(), String.t()} | {:error, String.t()}
  def ignore_fields(execution, assertion_id, path, opts, log_prefix) do
    paths = IgnoreFields.parse(path)

    with {:ok, test} <- fetch_test(execution, "ignore assertion field", log_prefix),
         :ok <- usable_paths(paths, path, "ignore_assertion_field", log_prefix) do
      test.id
      |> Review.edit_assertions(
        &AssertionHelpers.add_ignore_fields_to_assertion(&1, assertion_id, paths),
        Keyword.put(opts, :verdict, :ignore_rule)
      )
      |> edited("Now ignoring #{Enum.join(paths, ", ")} on this assertion", log_prefix)
    end
  end

  @doc """
  The tenant-wide twin of `ignore_fields/5`: the paths are added to the
  TENANT's assertion ignore list (as `user`; the Tenant's update policy is
  the gate), so every test stops comparing them. The execution's test is
  then touched, because a test's failing state only counts executions newer
  than it and a tenant rule writes nothing to the test; only that test, the
  others clear on their next run.

  `{:ok, %{globals: paths now ignored tenant-wide, test: the touched test or
  nil, message: …}}` or `{:error, message}`.
  """
  @spec ignore_globally(map() | nil, String.t(), term(), String.t(), String.t()) ::
          {:ok, %{globals: [String.t()], test: Test.t() | nil, message: String.t()}}
          | {:error, String.t()}
  def ignore_globally(execution, path, user, tenant_id, log_prefix) do
    paths = IgnoreFields.parse(path)

    with :ok <- usable_paths(paths, path, "globally_ignore_assertion_field", log_prefix),
         {:ok, tenant} <- fetch_tenant(tenant_id, log_prefix),
         {:ok, globals} <- write_globals(tenant, paths, user, log_prefix) do
      {:ok,
       %{
         globals: globals,
         test: touch_test(execution, user, tenant_id, log_prefix),
         message: "Now ignoring #{Enum.join(paths, ", ")} in every test in this tenant"
       }}
    end
  end

  @doc """
  The tenant's assertion-wide ignore paths. Read from the record rather than
  the settings ETS cache: the cache is refreshed asynchronously, and this has
  to reflect a "globally ignore" click immediately.
  """
  @spec ignore_globals(String.t() | nil, String.t()) :: [String.t()]
  def ignore_globals(tenant_id, log_prefix) do
    case load_tenant(tenant_id, log_prefix) do
      nil -> []
      tenant -> IgnoreFields.paths(tenant.assertion_ignored_field_patterns || [])
    end
  end

  @doc """
  The tenant, read as the system for the ignore rules (the write is the
  viewer's, `ignore_globally/5`); nil, logged, when it cannot be read.
  """
  @spec load_tenant(String.t() | nil, String.t()) :: struct() | nil
  def load_tenant(tenant_id, log_prefix) do
    case Ash.get(Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tenant} ->
        tenant

      {:error, error} ->
        Logger.error("[#{log_prefix}] Failed to load tenant #{tenant_id}: #{inspect(error)}")
        nil
    end
  end

  defp fetch_test(execution, action, log_prefix) do
    case execution_test(execution) do
      nil ->
        Logger.error("[#{log_prefix}] Cannot #{action}: test not loaded")
        {:error, "Could not load test"}

      test ->
        {:ok, test}
    end
  end

  defp not_redacted(observed, assertion_id, log_prefix) do
    if TestDisplayMasking.redacted_actual?(observed) do
      Logger.warning(
        "[#{log_prefix}] Cannot update assertion #{inspect(assertion_id)}: " <>
          "the observed value was redacted"
      )

      {:error,
       "The observed value was redacted before it was stored. Edit the assertion by hand."}
    else
      :ok
    end
  end

  defp usable_paths([], path, event, log_prefix) do
    Logger.error("[#{log_prefix}] #{event} got no usable path: #{inspect(path)}")
    {:error, "No field to ignore"}
  end

  defp usable_paths(_paths, _path, _event, _log_prefix), do: :ok

  defp fetch_tenant(tenant_id, log_prefix) do
    case load_tenant(tenant_id, log_prefix) do
      nil ->
        Logger.error("[#{log_prefix}] Cannot globally ignore: tenant #{tenant_id} not loaded")
        {:error, "Could not load tenant"}

      tenant ->
        {:ok, tenant}
    end
  end

  defp write_globals(tenant, paths, user, log_prefix) do
    existing = IgnoreFields.paths(tenant.assertion_ignored_field_patterns || [])
    merged_paths = Enum.uniq(existing ++ paths)
    merged = Enum.map(merged_paths, &%{"path" => &1, "reason" => "Ignored from failure review"})

    result =
      tenant
      |> Ash.Changeset.for_update(:update_testing, %{assertion_ignored_field_patterns: merged},
        actor: user
      )
      |> Ash.update(actor: user)

    case result do
      {:ok, updated} ->
        {:ok, IgnoreFields.paths(updated.assertion_ignored_field_patterns || merged)}

      {:error, error} ->
        Logger.error("[#{log_prefix}] Failed to write tenant ignore fields: #{inspect(error)}")
        {:error, "Failed to update tenant ignore rules"}
    end
  end

  defp touch_test(execution, user, tenant_id, log_prefix) do
    case execution_test(execution) do
      %Test{} = test ->
        result =
          test
          |> Ash.Changeset.for_update(:update, %{}, actor: user, tenant: tenant_id)
          |> Ash.Changeset.force_change_attribute(:updated_at, DateTime.utc_now())
          |> Ash.update(actor: user, tenant: tenant_id)

        case result do
          {:ok, updated} ->
            updated

          {:error, error} ->
            Logger.error(
              "[#{log_prefix}] Tenant ignore rule saved, but clearing the failing state " <>
                "of test #{test.id} failed: #{inspect(error)}"
            )

            nil
        end

      nil ->
        nil
    end
  end

  # `Review.edit_assertions/3` logs what failed; this only turns the answer
  # into what to say.
  defp edited({:ok, updated_test}, message, _log_prefix), do: {:ok, updated_test, message}

  defp edited({:error, :assertion_not_found}, _message, _log_prefix),
    do: {:error, "Assertion not found in test"}

  defp edited({:error, :busy}, _message, _log_prefix),
    do: {:error, "The test keeps changing - try again in a moment"}

  defp edited({:error, error}, _message, log_prefix) do
    Logger.error("[#{log_prefix}] Failed to update assertion: #{inspect(error)}")
    {:error, "Failed to update assertion"}
  end

  # ---- The response body pane ------------------------------------------------

  @doc """
  The answer to the body pane's control `event` ("prettify_body",
  "show_raw_body", "expand_nested_json", "collapse_nested_json") on the
  execution's recorded response, masked as the pane shows it:
  `{:ok, payload}` to push as "update_body_display", `:none` for nothing
  to do (logged), or `{:error, message}` (logged) for a body that is not
  valid JSON.
  """
  @spec body_event(String.t(), map(), map() | nil, String.t() | nil, String.t()) ::
          {:ok, map()} | :none | {:error, String.t()}
  def body_event("prettify_body", params, execution, tenant_id, _log_prefix) do
    payload = %{"body_id" => body_id(params), "is_prettified" => true}

    case response_body(execution, tenant_id) do
      nil -> {:ok, payload}
      body -> {:ok, Map.put(payload, "has_nested", nested_json?(body))}
    end
  end

  def body_event("show_raw_body", params, execution, tenant_id, _log_prefix) do
    payload = %{"body_id" => body_id(params), "is_prettified" => false}

    case response_body(execution, tenant_id) do
      body when is_binary(body) -> {:ok, Map.put(payload, "content", body)}
      _ -> {:ok, payload}
    end
  end

  def body_event("expand_nested_json", params, execution, tenant_id, log_prefix) do
    with body when is_binary(body) <- response_body(execution, tenant_id),
         {:ok, expanded} <- JsonFormatter.prettify_json_with_nested(body, true) do
      {:ok,
       %{
         "body_id" => body_id(params),
         "content" => expanded,
         "is_expanded" => true,
         "is_prettified" => true
       }}
    else
      nil ->
        # Nothing recorded to expand: the button is only rendered for a body
        # that exists, so reaching here means the execution changed underneath
        # the open details.
        Logger.warning(
          "[#{log_prefix}] Expand nested JSON with no recorded body for execution " <>
            inspect(execution && execution.id)
        )

        :none

      other ->
        # A malformed or truncated recorded body. Say so rather than letting
        # the click do nothing with no trace for support to search for.
        Logger.warning(
          "[#{log_prefix}] Failed to expand nested JSON for execution " <>
            "#{inspect(execution && execution.id)}: #{inspect(other)}"
        )

        {:error, "Could not expand nested JSON — the recorded body is not valid JSON"}
    end
  end

  def body_event("collapse_nested_json", params, _execution, _tenant_id, _log_prefix),
    do: {:ok, %{"body_id" => body_id(params), "is_collapsed" => true}}

  # The body_display buttons send the id hyphenated or underscored depending
  # on whether the markup or the JS hook rewrote them.
  defp body_id(params), do: params["body_id"] || params["body-id"]

  # The one body the details show, the response, masked as `body_display`
  # shows it: the Raw, Prettify and nested-JSON controls send this text to
  # the page.
  defp response_body(nil, _tenant_id), do: nil

  defp response_body(execution, tenant_id) do
    case TestExecutionComponents.response_body_record(execution) do
      %{response_text_body: body} -> TestDisplayMasking.body(body, tenant_id)
      _ -> nil
    end
  end

  defp nested_json?(text) do
    case Jason.decode(text) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _ -> false
    end
  end
end
