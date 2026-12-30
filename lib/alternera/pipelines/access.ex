defmodule Alternera.Pipelines.Access do
  @moduledoc """
  A pipeline's access block: who may run it once it is picked
  (`access_groups`, `access_clients`, `access_scopes`).

  Pipelines are picked by host pattern, conditions and priority, so a check
  inside one pipeline is passed by a request that misses it and lands on
  another. The access block is checked after the pick instead, as
  `Runner.cascade_step/2` enters the pipeline: a client it does not allow is
  refused there, before any of the pipeline's steps runs, and the request
  does not fall through to a lower-priority pipeline.

  A block with all three lists empty allows anyone. Otherwise the client
  must have signed in, and:

  * when `access_groups` or `access_clients` is set, be a client
    named in `access_clients` or be in a group of `access_groups` (the
    groups `Proxy.ClientGroups` stamped into the request's `auth_info`; an
    unmapped token subject's come from its token, `Proxy.JwtSignIn`);
  * when `access_scopes` is set, carry every one of them (`auth_info.scopes`,
    from the token it signed in with; a client signed in another way
    carries none).

  A request has signed in when it names a client (either door) or a token
  subject mapped to no client. An anonymous client is never allowed by a
  block.

  The refusal is an error stop of type `forbidden` with status 403
  (`Runner.Error`), marked `refused` so no On error and no catch sees it:
  a handler that answered would undo the block. The proxy's error answer
  (`Pipelines.ErrorAnswer`) is sent, and the pipeline's execution records the
  error.

  A Call step's pipeline is not checked: the pipeline that calls it was.

  ## A call with a draft token

  A draft's block may be looser than the one its pipeline has Live, and a
  token must not open what the same call without it is refused. The engine
  asks who Live lets in before anything of the draft runs
  (`live_refusal/2`), and the runner asks again for the request each Continue
  of the draft hands on, which its steps may have changed. A pipeline of the
  draft's set also carries its Live block (`:live_block`), which `allows?/2`
  holds the caller to besides the draft's own.
  """

  alias Alternera.Pipelines.AllowedMethods
  alias Alternera.Pipelines.BodyMatch
  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Proxy.ClientGroups
  alias Alternera.RegexCache
  alias Ash.Resource.Info, as: ResourceInfo

  @doc """
  What is wrong with the group names `groups`, in words: the ones the
  resource refuses and the rule they break; nil when it takes them all.
  The editor and the save check (`Pipelines.Validation`) say it this way
  rather than as the resource's pattern.
  """
  @spec groups_problem([term()]) :: String.t() | nil
  def groups_problem(groups),
    do:
      problem(
        groups,
        item_pattern(:access_groups),
        "a group name is lower-case letters, digits, '.', '_' and '-', " <>
          "starting with a letter or digit, up to 64 characters"
      )

  @doc "As `groups_problem/1`, for the scopes `scopes`."
  @spec scopes_problem([term()]) :: String.t() | nil
  def scopes_problem(scopes),
    do:
      problem(
        scopes,
        item_pattern(:access_scopes),
        "a scope is 1 to 128 printable characters, with no space, quote or backslash"
      )

  @doc """
  How many entries the resource takes in the access list `field`
  (`:access_groups`, `:access_scopes` or `:access_clients`).
  """
  @spec max_count(atom()) :: pos_integer()
  def max_count(field), do: Keyword.fetch!(constraints(field), :max_length)

  @doc """
  What is wrong with the length of the access list `field` holding
  `values`, in the editor's words (`at most 32 groups`); nil when it fits.
  """
  @spec count_problem(atom(), [term()]) :: String.t() | nil
  def count_problem(field, values) do
    max = max_count(field)

    if length(List.wrap(values)) > max do
      noun = field |> Atom.to_string() |> String.replace_prefix("access_", "")
      "at most #{max} #{noun}"
    end
  end

  # The pattern the resource holds each item of `field` to (`Pipeline`'s
  # `items: [match: …]`), read from it so the words never judge by another.
  # Ash keeps a `~r` constraint as the call that compiles it (`Spark.Regex`).
  defp item_pattern(field) do
    case constraints(field)[:items][:match] do
      %Regex{} = pattern -> pattern
      {module, function, args} -> apply(module, function, args)
    end
  end

  defp constraints(field), do: ResourceInfo.attribute(Pipeline, field).constraints

  defp problem(values, pattern, rule) do
    case Enum.reject(
           List.wrap(values),
           &(is_binary(&1) and RegexCache.match_compiled?(pattern, &1))
         ) do
      [] -> nil
      bad -> "#{Enum.map_join(bad, ", ", &inspect/1)}: #{rule}"
    end
  end

  @doc "Whether `pipeline` has an access block."
  @spec restricted?(map()) :: boolean()
  def restricted?(pipeline),
    do: groups(pipeline) != [] or clients(pipeline) != [] or scopes(pipeline) != []

  @doc """
  Whether the caller of `request` may run `pipeline`. A request an API
  that checks access let through (`:api_access`, set by
  `Pipelines.Engine`) has been decided there: the pipeline's own block
  steps aside. The grant is for the call as it arrived (`grant/2`): a
  request a step has pointed elsewhere meets the block. A `:live_block`
  does not step aside: the engine leaves it out where the API granted the
  call Live.
  """
  @spec allows?(map(), map()) :: boolean()
  def allows?(%{live_block: block} = pipeline, request) do
    allows?(block, Map.delete(request, :api_access)) and
      allows?(Map.delete(pipeline, :live_block), request)
  end

  def allows?(pipeline, request) do
    auth_info = Map.get(request, :auth_info)

    not restricted?(pipeline) or grant_holds?(request) or
      (ClientGroups.signed_in?(auth_info) and who_allowed?(pipeline, auth_info) and
         scopes_held?(pipeline, auth_info))
  end

  @typedoc "The API that let a call through, and the call it was asked about."
  @type grant :: {String.t(), tuple()}

  @doc """
  `request` marked as let through by the API `api_id` (`:api_access`), for
  the method, host, port and path it has now.
  """
  @spec grant(map(), String.t()) :: map()
  def grant(request, api_id), do: Map.put(request, :api_access, {api_id, target(request)})

  defp grant_holds?(%{api_access: {_api_id, target}} = request), do: target(request) == target
  defp grant_holds?(_request), do: false

  @doc "The access block of `pipeline` alone."
  @spec block(map()) :: map()
  def block(pipeline) do
    %{
      access_groups: groups(pipeline),
      access_clients: clients(pipeline),
      access_scopes: scopes(pipeline)
    }
  end

  @typedoc """
  What Live lets in, for a call with a draft token: the sets Live runs (the
  list and, compiled, the module's `match_definitions/0`), the API that
  granted the call, and the call as it arrived.
  """
  @type live :: %{sets: [[map()]], api: grant() | nil, arrived: tuple()}

  @doc "The `t:live/0` of `sets` for `request` as it arrived, with the engine's `:api_access`."
  @spec live([[map()]], map()) :: live()
  def live(sets, request) do
    %{
      sets: Enum.filter(sets, fn set -> Enum.any?(set, &restricted?/1) end),
      api: Map.get(request, :api_access),
      arrived: target(request)
    }
  end

  @doc """
  The refusal Live would give the client of `request`, or nil: of the first
  pipeline of a set, in the order the cascade enters them, whose block does
  not allow it. No step runs.

  An API's grant is for the call as it arrived: a request a step has pointed
  elsewhere meets the blocks. While the body is not read yet
  (`body_match: :assumed`) a body condition holds, and the pipelines after
  its pipeline are asked too, since it may not. So are the ones after a
  Continue, for the request as it is: what the steps before it would change
  is not known here.
  """
  @spec live_refusal(live(), map()) :: Error.t() | nil
  def live_refusal(live, request) do
    request =
      if live.api,
        do: Map.put(request, :api_access, live.api),
        else: Map.delete(request, :api_access)

    Enum.find_value(live.sets, &refusal(&1, request))
  end

  @doc """
  `live_refusal/2` for a request `pipeline` sends upstream: only where its
  steps pointed it elsewhere than it arrived, and not when Live runs this very
  revision, which would send it there too.
  """
  @spec sent_elsewhere_refusal(live(), map(), map()) :: Error.t() | nil
  def sent_elsewhere_refusal(live, pipeline, request) do
    if target(request) != live.arrived and not runs_live?(live, pipeline),
      do: live_refusal(live, request)
  end

  defp runs_live?(live, %{id: id, revision: revision}) when is_integer(revision),
    do:
      Enum.any?(live.sets, fn set ->
        Enum.any?(set, &match?(%{id: ^id, revision: ^revision}, &1))
      end)

  defp runs_live?(_live, _pipeline), do: false

  defp target(request),
    do: {request[:method], request[:host], request[:port], request[:path]}

  defp refusal(pipelines, request) do
    target = Matcher.request_target(request)
    assumed? = Map.get(request, :body_match) == :assumed

    pipelines
    |> Enum.sort_by(& &1.priority)
    |> Enum.reduce_while(nil, fn pipeline, nil ->
      cond do
        not Matcher.matches?(pipeline, request, target) -> {:cont, nil}
        not allows?(pipeline, request) -> {:halt, forbidden(pipeline[:id])}
        assumed? and BodyMatch.body_conditions?(pipeline) -> {:cont, nil}
        AllowedMethods.continue?(pipeline) -> {:cont, nil}
        true -> {:halt, nil}
      end
    end)
  end

  @doc "The error a refused client's request stops with, for `pipeline_id`."
  @spec forbidden(String.t() | nil) :: Error.t()
  def forbidden(pipeline_id) do
    Error.new("forbidden", ErrorAnswer.sentence("forbidden", 403),
      status: 403,
      pipeline_id: pipeline_id
    )
  end

  defp who_allowed?(pipeline, auth_info) do
    case {groups(pipeline), clients(pipeline)} do
      {[], []} ->
        true

      {groups, clients} ->
        Map.get(auth_info, :client_id) in clients or
          Enum.any?(Map.get(auth_info, :groups) || [], &(&1 in groups))
    end
  end

  defp scopes_held?(pipeline, auth_info) do
    held = Map.get(auth_info, :scopes) || []
    Enum.all?(scopes(pipeline), &(&1 in held))
  end

  defp groups(pipeline), do: field(pipeline, :access_groups)
  defp clients(pipeline), do: field(pipeline, :access_clients)
  defp scopes(pipeline), do: field(pipeline, :access_scopes)

  defp field(pipeline, key) do
    case Map.get(pipeline, key, Map.get(pipeline, Atom.to_string(key))) do
      list when is_list(list) -> list
      _ -> []
    end
  end
end
