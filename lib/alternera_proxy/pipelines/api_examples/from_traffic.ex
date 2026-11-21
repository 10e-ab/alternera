defmodule AlterneraProxy.Pipelines.ApiExamples.FromTraffic do
  @moduledoc """
  **From traffic** on a definition's Examples sub-tab: examples made from
  the recorded traffic to the definition's hosts, one for each operation
  and response status seen, under the key `traffic-<status>`
  (`traffic-200`, `traffic-404`).

  `plan/3` says what a run would make, without writing. It reads the
  exchanges the drift report's traffic check reads (`Traffic.heads/3`:
  the last `Traffic.window_days/0` days, the newest `Traffic.limit/0`),
  finds each one's operation as Save as example does (the path less the
  base path, `TrafficDrift.find/2`; a `HEAD` is not taken for a `GET`),
  and groups them by operation and status. A group whose key an example
  of the operation has already is left alone, so a second run adds only
  the statuses that are new; the operation's other examples are kept.

  For each group it reads the newest `candidates/0` exchanges whose
  bodies the recording kept whole (none cut, none larger than the tenant
  inspects) and picks one, in this order:

    1. one whose example fits the schemas (`ExampleFit.check/2`) with
       nothing left out by masking;
    2. one that fits, with something left out;
    3. the newest, its misfits warnings as on any example.

  A candidate whose example the save would refuse (it names a status or a
  part the definition does not have, `Examples.missing/2`) is passed
  over. A group with no whole exchange, or none the save would take, is
  named in the plan with the reason and not made.

  Each example is the exchange as Save as example takes it
  (`SaveAs.scenario/4`, `FromExchange`): under the tenant's own masking
  whoever runs it, a masked value left out, credentials, cookies and the
  tenant's masked headers never taken. The plan lists what each leaves
  out.

  `run/2` makes the examples of the confirmed plan: it reads each chosen
  exchange again, writes its scenario and creates the example through the
  resource's create with its save checks (`ApiExamples.Validate`), so one
  refused is named and the rest are still made. A key taken since the
  plan is skipped, and so is an exchange no longer stored. At most
  `max_examples/0` are planned at once; the plan counts the rest, for a
  next run.
  """

  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiDefinitions.Traffic
  alias AlterneraProxy.Pipelines.ApiDefinitions.TrafficDrift
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples.Listing
  alias AlterneraProxy.Pipelines.ApiExamples.SaveAs
  alias AlterneraProxy.Pipelines.YamlSource
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Settings

  @log "[ApiExamples.FromTraffic]"
  @candidates 3
  @max_examples 50

  @type item :: %{
          operation: String.t(),
          key: String.t(),
          exchange_id: String.t(),
          requested_at: DateTime.t(),
          fits: boolean(),
          left_out: [String.t()]
        }

  @type plan :: %{
          items: [item()],
          more: non_neg_integer(),
          have: non_neg_integer(),
          unmade: [%{group: String.t(), reason: String.t()}],
          requests: non_neg_integer(),
          unmatched: non_neg_integer()
        }

  @type result :: %{
          created: [struct()],
          skipped: [String.t()],
          failed: [%{operation: String.t(), key: String.t(), reason: String.t()}]
        }

  @doc "How many of a group's newest whole exchanges are read to pick from."
  @spec candidates() :: pos_integer()
  def candidates, do: @candidates

  @doc "How many examples one plan makes at most."
  @spec max_examples() :: pos_integer()
  def max_examples, do: @max_examples

  @doc "The key of the example of `status`."
  @spec key(integer() | String.t()) :: String.t()
  def key(status), do: "traffic-#{status}"

  @doc """
  What a run would make for `definition`, which has `examples` already,
  as `opts` (`actor`, `tenant`): `{:ok, plan}`, or `{:error, reason}`
  when the definition does not compile or the traffic cannot be read.
  `plan` holds:

    * `items`: the examples it would make, each with the exchange it
      chose, whether that fits the schemas and what it leaves out;
    * `more`: how many more past `max_examples/0`;
    * `have`: the operation and status pairs seen that have their key
      already;
    * `unmade`: the `operation key` pairs seen that it cannot make, each
      with the reason: no whole exchange, or what of the newest the
      definition does not have (a status it does not list, say);
    * `requests` and `unmatched`: the exchanges read, and those under no
      operation (outside the base path, or no operation at the path).

  `compiled` is the definition compiled, by a caller that has it;
  `traffic` options go to `Traffic.heads/3` (`now`).
  """
  @spec plan(map(), [struct()], keyword()) :: {:ok, plan()} | {:error, String.t()}
  def plan(definition, examples, opts) do
    with %{} = compiled <- compiled(definition, opts),
         {:ok, hosts} <- hosts(definition),
         {:ok, heads} <-
           Traffic.heads(definition.tenant_id, hosts, Keyword.get(opts, :traffic, [])) do
      {:ok, plan_from(definition, compiled, examples, heads, opts)}
    else
      nil -> {:error, "#{definition.name} does not compile, so no operation can be found"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp plan_from(definition, compiled, examples, heads, opts) do
    taken = MapSet.new(examples, &{&1.operation, &1.key})
    operations = List.wrap(compiled["operations"])

    {groups, unmatched} =
      Enum.reduce(heads, {%{}, 0}, fn head, {groups, unmatched} ->
        case group_of(compiled["base_path"], operations, head) do
          nil -> {groups, unmatched + 1}
          group -> {Map.update(groups, group, [head], &[head | &1]), unmatched}
        end
      end)

    # Oldest first in each group after the prepends: newest first again.
    groups = Map.new(groups, fn {group, heads} -> {group, Enum.reverse(heads)} end)
    {have, open} = Enum.split_with(Enum.sort(Map.keys(groups)), &MapSet.member?(taken, &1))
    {planned, later} = Enum.split(open, @max_examples)
    masked_headers = Settings.get_mask_headers(definition.tenant_id)

    {items, unmade} =
      Enum.reduce(planned, {[], []}, fn {operation, key} = group, {items, unmade} ->
        whole = groups |> Map.fetch!(group) |> Enum.filter(& &1.whole) |> Enum.take(@candidates)

        case pick(whole, operation, definition, compiled, masked_headers, opts) do
          {:ok, item} ->
            {[Map.put(item, :key, key) | items], unmade}

          {:error, reason} ->
            {items, [%{group: "#{operation} #{key}", reason: reason} | unmade]}
        end
      end)

    %{
      items: Enum.reverse(items),
      more: length(later),
      have: length(have),
      unmade: Enum.reverse(unmade),
      requests: length(heads),
      unmatched: unmatched
    }
  end

  # `{operation, key}` of an exchange, or nil: under no operation, a
  # `HEAD` the operation is a `GET` of, or no response.
  defp group_of(_base, _operations, %{status: nil}), do: nil

  defp group_of(base, operations, head) do
    with {:ok, path} <- BasePath.strip(base, head.path),
         %{"method" => method} = op when method == head.method <-
           TrafficDrift.find(operations, %{method: head.method, path: path}) do
      {op["method"] <> " " <> op["path"], key(head.status)}
    else
      _none -> nil
    end
  end

  # The best of a group's candidates, read in full, newest first:
  # `{:ok, item}`, or `{:error, reason}` when none could be read or made
  # into an example of `operation` the save would take, the newest one's
  # reason.
  defp pick([], _operation, _definition, _compiled, _masked_headers, _opts),
    do: {:error, "no exchange recorded whole"}

  defp pick(heads, operation, definition, compiled, masked_headers, opts) do
    heads
    |> Enum.reduce_while({:error, nil}, fn head, best ->
      case candidate(head, operation, definition, compiled, masked_headers, opts) do
        {:ok, item} ->
          best = better(best, item)
          if rank(item) == {0, 0}, do: {:halt, best}, else: {:cont, best}

        {:error, reason} ->
          {:cont, first_reason(best, reason)}
      end
    end)
    |> case do
      {:error, nil} -> {:error, "no exchange could be read"}
      result -> result
    end
  end

  defp candidate(head, operation, definition, compiled, masked_headers, opts) do
    with {:ok, scenario} <-
           scenario(head.id, operation, compiled, masked_headers, definition.tenant_id, opts),
         [] <- Examples.missing(definition.document, %{operation: operation, body: scenario.body}) do
      {:ok,
       %{
         operation: operation,
         exchange_id: head.id,
         requested_at: head.requested_at,
         fits: ExampleFit.check(compiled, %{operation: operation, body: scenario.body}) == [],
         left_out: scenario.left_out
       }}
    else
      {:error, reason} -> {:error, reason}
      missing -> {:error, "the definition has no #{Enum.join(missing, ", ")}"}
    end
  end

  # The earlier (newer) one wins a tie; a reason is kept only while no
  # candidate is usable, the newest one's.
  defp better({:ok, best}, item), do: {:ok, if(rank(item) < rank(best), do: item, else: best)}
  defp better({:error, _reason}, item), do: {:ok, item}

  defp first_reason({:error, nil}, reason), do: {:error, reason}
  defp first_reason(best, _reason), do: best

  defp rank(item), do: {if(item.fits, do: 0, else: 1), if(item.left_out == [], do: 0, else: 1)}

  # Exchange `id` read as the actor, made into an example of `operation`.
  defp scenario(id, operation, compiled, masked_headers, tenant_id, opts) do
    with {:ok, exchange} <- load(id, opts),
         {:ok, %{operation: ^operation} = scenario} <-
           SaveAs.scenario(tenant_id, compiled, SaveAs.request_of(exchange), masked_headers) do
      {:ok, scenario}
    else
      {:ok, %{operation: other}} ->
        {:error, "the exchange is now under #{other}, not #{operation}"}

      {:error, reason} ->
        Logger.warning("#{@log} exchange #{id} not taken for #{operation}: #{reason}")
        {:error, reason}
    end
  end

  # Read raw, as the actor: `SaveAs.scenario/4` masks it with the
  # tenant's settings.
  defp load(id, opts) do
    tenant_id = Keyword.fetch!(opts, :tenant)

    case Ash.get(HttpExchange, id,
           actor: Keyword.get(opts, :actor),
           tenant: tenant_id,
           not_found_error?: false
         ) do
      {:ok, %HttpExchange{} = exchange} ->
        {:ok, exchange}

      {:ok, nil} ->
        {:error, "the exchange is no longer stored"}

      {:error, error} ->
        Logger.error(
          "#{@log} exchange #{id} of tenant #{tenant_id} could not be read: " <>
            ErrorMessage.detailed(error)
        )

        {:error, "the exchange could not be read"}
    end
  end

  @doc """
  Makes the examples of `items` (a confirmed plan's) for `definition`, as
  `opts` (`actor`, `tenant`; `compiled` as in `plan/3`): `{:ok, result}`,
  or `{:error, reason}` when the examples cannot be read or the
  definition does not compile. `skipped` names the `operation key` pairs
  an example took since the plan.
  """
  @spec run(map(), [item()], keyword()) :: {:ok, result()} | {:error, String.t()}
  def run(definition, items, opts) do
    {compiled, opts} = Keyword.pop_lazy(opts, :compiled, fn -> Listing.compile(definition) end)

    with %{} <- compiled,
         {:ok, examples} <- read(definition, opts) do
      taken = MapSet.new(examples, &{&1.operation, &1.key})
      masked_headers = Settings.get_mask_headers(definition.tenant_id)

      result =
        Enum.reduce(items, %{created: [], skipped: [], failed: []}, fn item, acc ->
          if MapSet.member?(taken, {item.operation, item.key}) do
            %{acc | skipped: ["#{item.operation} #{item.key}" | acc.skipped]}
          else
            case create(definition, compiled, item, masked_headers, opts) do
              {:ok, example} ->
                %{acc | created: [example | acc.created]}

              {:error, reason} ->
                failure = %{operation: item.operation, key: item.key, reason: reason}
                %{acc | failed: [failure | acc.failed]}
            end
          end
        end)

      {:ok,
       %{
         created: Enum.reverse(result.created),
         skipped: Enum.reverse(result.skipped),
         failed: Enum.reverse(result.failed)
       }}
    else
      nil -> {:error, "#{definition.name} does not compile, so no operation can be found"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create(definition, compiled, item, masked_headers, opts) do
    with {:ok, scenario} <-
           scenario(
             item.exchange_id,
             item.operation,
             compiled,
             masked_headers,
             definition.tenant_id,
             opts
           ),
         {:ok, example} <-
           ApiExample.create(
             %{
               tenant_id: definition.tenant_id,
               api_definition_id: definition.id,
               operation: item.operation,
               key: item.key,
               source: YamlSource.write(scenario.body)
             },
             opts
           ) do
      {:ok, example}
    else
      {:error, reason} when is_binary(reason) ->
        Logger.warning(
          "#{@log} #{item.operation} #{item.key} of #{definition.id} not made: #{reason}"
        )

        {:error, reason}

      {:error, error} ->
        Logger.warning(
          "#{@log} #{item.operation} #{item.key} of #{definition.id} not made: " <>
            ErrorMessage.detailed(error)
        )

        {:error, ErrorMessage.human(error)}
    end
  end

  defp compiled(definition, opts),
    do: Keyword.get_lazy(opts, :compiled, fn -> Listing.compile(definition) end)

  defp hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} ->
        {:ok, hosts}

      {:error, error} ->
        Logger.error("#{@log} the hosts of #{definition.id} could not be read: #{inspect(error)}")
        {:error, "The definition's hosts could not be read"}
    end
  end

  defp read(definition, opts) do
    case ApiExample.for_definition(definition.id, opts) do
      {:ok, examples} ->
        {:ok, examples}

      {:error, error} ->
        Logger.error(
          "#{@log} the examples of #{definition.id} could not be read: " <>
            ErrorMessage.detailed(error)
        )

        {:error, "The examples could not be read: #{ErrorMessage.human(error)}"}
    end
  end
end
