defmodule Alternera.Proxy.DraftCall do
  @moduledoc """
  The `Alternera-Draft` header: a call from outside the app (Postman, a
  client at a reverse site, a client of the forward proxy) that runs one
  request's drafts laid over the saved pipelines, or the pipelines as saved.

  The header's value is a draft token (`Pipelines.DraftToken`):
  `alternera_dt_` and 43 URL-safe characters (32 random bytes). A door takes
  the header out of the request head where it parses the head (`take/1`),
  and keeps the token's SHA-256 alone, so no pipeline, recording, label or
  upstream sees the header or the token. After loop check, sign-in, allowed
  networks and usage plan it asks `check/2` what the token stands for:

    * no header: `:none`, and nothing else is done;
    * a good token: `{:ok, draft}`, put on the request's `auth_info`
      (`put/2`);
    * a good token of a client that did not sign in: a refusal too. A token
      works only together with a client's own sign-in, by any method the door
      takes, an address reserved to the client included, never alone;
    * anything else: a refusal. The header is never ignored, because the
      call would then run Live while its sender believes it runs a draft.

  Every refusal for what the token is (empty, malformed, sent twice,
  unknown, another tenant's, expired, ended, a request that holds no draft any
  more, a site that does not take the header, a client that did not sign in) is the same 403 with the same
  text, so the answer says nothing about the token; the reason goes to the
  monitor. An address that sends too
  many bad tokens gets 429 from a bucket of its own
  (`AuthRateLimiter.draft_key/1`), which neither sign-in nor an ordinary call
  reads. A good token still works from such an address, within the limiter's
  budget of lookups. A token that ended or expired is not counted: it is
  somebody's old token, not a guess. A lookup the database does not answer
  is 503.

  The token is read on every call, one statement on the index of its hash,
  with no cache: ending a token, closing its request or taking its owner's
  role away applies on the next call, on every node.
  """

  require Logger

  alias Alternera.DraftTokenText
  alias Alternera.HeaderUtils
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.AuthRateLimiter

  @header "alternera-draft"
  @ran_header "alternera-ran"
  @prefix DraftTokenText.prefix()
  @token_bytes 32
  @secret_length 43
  @hint_length byte_size(@prefix) + 4

  @refused_text "The Alternera-Draft header was not accepted. Nothing was run."
  @unavailable_text "The Alternera-Draft header could not be checked. Nothing was run. Try again."
  @unknown "the token is not known"
  @no_store {"cache-control", "private, no-store"}

  # RFC 9213 (targeted fields) and the older ones content delivery networks
  # read before `Cache-Control`.
  @cache_fields ~w(cdn-cache-control cloudflare-cdn-cache-control surrogate-control expires)

  @nothing_recorded %{
    ran: nil,
    request_id: nil,
    reference: nil,
    base: nil,
    token_id: nil,
    refused: nil
  }

  @typedoc "What a head carried: no header, one well-formed token's hash, or anything else."
  @type presented :: nil | {:hash, String.t()} | :malformed

  @typedoc "What an accepted token runs, as `auth_info.draft_call` carries it."
  @type draft :: %{
          required(:token_id) => String.t() | nil,
          required(:token_name) => String.t() | nil,
          required(:owner_id) => String.t() | nil,
          required(:kind) => :request | :saved,
          required(:request_id) => String.t() | nil,
          required(:reference) => String.t() | nil,
          optional(:carried?) => true
        }

  @typedoc "Where a token is presented."
  @type door :: %{
          tenant_id: String.t() | nil,
          client_ip: tuple() | binary() | nil,
          accepted?: boolean(),
          signed_in?: boolean()
        }

  @type refusal :: %{
          status: 403 | 429 | 503,
          text: String.t(),
          headers: [{String.t(), String.t()}],
          reason: String.t()
        }

  @doc "The request header's name, lower case."
  @spec header() :: String.t()
  def header, do: @header

  @doc "The response header that says what a draft call ran, lower case."
  @spec ran_header() :: String.t()
  def ran_header, do: @ran_header

  @doc "What every draft token starts with."
  @spec token_prefix() :: String.t()
  def token_prefix, do: @prefix

  @doc "The text of the one 403."
  @spec refused_text() :: String.t()
  def refused_text, do: @refused_text

  @doc "The header that keeps a draft's answer, or a refusal, out of every cache."
  @spec no_store() :: {String.t(), String.t()}
  def no_store, do: @no_store

  ## The token

  @doc "A new token."
  @spec mint() :: String.t()
  def mint,
    do: @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(@token_bytes), padding: false)

  @doc "The stored form of `token`: its lower-case hex SHA-256."
  @spec hash(String.t()) :: String.t()
  def hash(token) when is_binary(token),
    do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

  @doc "The first characters of `token`, which a list tells tokens apart by."
  @spec hint(String.t()) :: String.t()
  def hint(token) when byte_size(token) >= @hint_length, do: binary_part(token, 0, @hint_length)

  @doc "See `Alternera.DraftTokenText.mask/1`."
  @spec mask(term()) :: term()
  defdelegate mask(value), to: DraftTokenText

  ## The head

  @doc """
  What the header list `headers` (names lower case) presents, and the list
  without the header. The list comes back as it was when it carries none.
  """
  @spec take([{String.t(), String.t()}]) :: {presented(), [{String.t(), String.t()}]}
  def take(headers) do
    if List.keymember?(headers, @header, 0) do
      {taken, rest} = Enum.split_with(headers, fn {name, _value} -> name == @header end)
      {presented(Enum.map(taken, &elem(&1, 1))), rest}
    else
      {nil, headers}
    end
  end

  @doc "`take/1` for a header map whose names are spelled as the client sent them."
  @spec take_map(map()) :: {presented(), map()}
  def take_map(headers) do
    {taken, rest} = Enum.split_with(headers, fn {name, _value} -> own?(name) end)

    if taken == [],
      do: {nil, headers},
      else: {presented(Enum.map(taken, &elem(&1, 1))), Map.new(rest)}
  end

  defp own?(name), do: HeaderUtils.lower?(to_string(name), @header)

  @doc "What the values of every `Alternera-Draft` line of one head present."
  @spec presented([term()]) :: presented()
  def presented([]), do: nil

  def presented([<<@prefix, secret::binary-size(@secret_length)>> = token]) do
    if url_safe?(secret), do: {:hash, hash(token)}, else: :malformed
  end

  def presented(_values), do: :malformed

  defp url_safe?(<<c, rest::binary>>)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?-, ?_],
       do: url_safe?(rest)

  defp url_safe?(<<>>), do: true
  defp url_safe?(_other), do: false

  ## The check

  @doc """
  Whether a door takes the header: the forward door always (its client
  signed in, or it has no tenant), a reverse site when a tenant admin
  switched it on (`ReverseSite.accept_draft_calls`).
  """
  @spec accepted_at?(map() | nil) :: boolean()
  def accepted_at?(nil), do: true
  def accepted_at?(reverse), do: Map.get(reverse, :accept_draft_calls, false) == true

  @doc "What `presented` stands for at `door`. See the moduledoc."
  @spec check(presented(), door()) :: :none | {:ok, draft()} | {:refuse, refusal()}
  def check(nil, _door), do: :none

  def check(_presented, %{accepted?: false}),
    do: refuse("this site does not accept draft calls")

  def check(_presented, %{tenant_id: nil}),
    do: refuse("the call has no tenant to run a draft of")

  # Before the token is read, so that the call learns nothing about it.
  def check(_presented, %{signed_in?: false}) do
    refuse(
      "the client did not sign in: a draft token works only together with a client's own " <>
        "sign-in. A site that takes draft calls needs its Sign-in set to Optional or Required"
    )
  end

  def check(:malformed, door), do: failed("the token is malformed or was sent twice", door)

  def check({:hash, hash}, door) do
    key = AuthRateLimiter.draft_key(door.client_ip)

    if AuthRateLimiter.blocked?(key) and not AuthRateLimiter.blocked_lookup_allowed?(key),
      do: blocked(key),
      else: hash |> read() |> judge(door)
  end

  defp judge({:ok, row}, door) do
    case refusal_of(row, door.tenant_id) do
      nil -> accept(row)
      {:counted, reason} -> failed(reason, door)
      reason -> refuse(reason)
    end
  end

  defp judge(:unknown, door), do: failed(@unknown, door)

  defp judge(:unavailable, _door) do
    {:refuse,
     %{
       status: 503,
       text: @unavailable_text,
       headers: [@no_store],
       reason: "the token could not be read"
     }}
  end

  # Why the token of `row` does not run a draft for `tenant_id`, or nil.
  # Another tenant's token is a guess here, and reads as one: the reason is
  # shown to this tenant, which is not told that the token exists. The rest is
  # the tenant's own token.
  defp refusal_of(%{tenant_id: tenant_id}, asked) when tenant_id != asked,
    do: {:counted, @unknown}

  defp refusal_of(row, _asked) do
    cond do
      row.ended_at != nil ->
        "the token \"#{row.name}\" was ended"

      expired?(row.expires_at) ->
        "the token \"#{row.name}\" has expired"

      not owner?(row) ->
        "the owner of the token \"#{row.name}\" is no longer an admin or a developer"

      true ->
        closed(row)
    end
  end

  # Building or declining a request writes the end on its tokens
  # (`Intakes.Changes.EndDraftTokens`); this holds should one be missed.
  defp closed(%{kind: "request", request_status: status})
       when status in ["built", "declined", nil],
       do: "the token's request is closed"

  # Its drafts were put into their pipelines or discarded. What is saved now is
  # not what the sender asked for, so it is not run in their place.
  defp closed(%{kind: "request", holds_draft: false}),
    do: "the token's request holds no draft any more"

  defp closed(%{kind: "saved", release_control: false}),
    do: "release control is off, so Live is what is saved"

  defp closed(_row), do: nil

  defp expired?(at), do: DateTime.compare(at, DateTime.utc_now()) != :gt

  defp owner?(%{owner_disabled: true}), do: false

  defp owner?(%{role: role, member_disabled: false}) when role in ["tenant_admin", "developer"],
    do: true

  defp owner?(%{super_admin: super_admin}),
    do: SuperAdminCheck.user?(%{is_super_admin: super_admin})

  defp accept(row) do
    if is_nil(row.first_used_at), do: first_used(row)

    {:ok,
     %{
       token_id: row.id,
       token_name: row.name,
       owner_id: row.owner_id,
       kind: if(row.kind == "saved", do: :saved, else: :request),
       request_id: row.request_id,
       reference: row.request_id && reference(row.request_id)
     }}
  end

  @doc """
  How a request is named where its title cannot go (a header, a log line):
  the last eight characters of its id. The first ones are the time it was
  made, which every request of the same minute shares.
  """
  @spec reference(String.t()) :: String.t()
  def reference(request_id), do: binary_part(request_id, byte_size(request_id), -8)

  defp refuse(reason),
    do: {:refuse, %{status: 403, text: @refused_text, headers: [@no_store], reason: reason}}

  # A bad token: counted, and answered 403 until the address is blocked.
  defp failed(reason, door) do
    key = AuthRateLimiter.draft_key(door.client_ip)

    if AuthRateLimiter.blocked?(key) do
      blocked(key)
    else
      AuthRateLimiter.record_failure(key)
      refuse(reason)
    end
  end

  defp blocked(key) do
    seconds = key |> AuthRateLimiter.blocked_for_ms() |> Kernel./(1000) |> ceil() |> max(1)

    {:refuse,
     %{
       status: 429,
       text: "Too Many Requests",
       headers: [{"retry-after", Integer.to_string(seconds)}, @no_store],
       reason: "too many draft tokens that were not accepted came from this address"
     }}
  end

  ## What an accepted draft leaves on the request

  @doc """
  `auth_info` with `draft` on it, for the pipelines (`Pipelines.Engine`) and
  the recording.
  """
  @spec put(map() | nil, draft()) :: map()
  def put(auth_info, draft), do: Map.put(auth_info || %{}, :draft_call, draft)

  @doc """
  `put/2` for a call the steps of a draft call make (`Proxy.ForwardCall`): it
  runs the draft too, and its answer, which the steps read, gets none of
  `answer_fields/1`, so a cache or a step sees what it would see Live.
  """
  @spec carry(map() | nil, draft()) :: map()
  def carry(auth_info, draft), do: put(auth_info, Map.put(draft, :carried?, true))

  @doc """
  The fields the final answer of a draft call carries, whoever wrote it:
  `Alternera-Ran`, what ran (`draft <reference>` or `saved`), and a
  `Cache-Control` no cache may keep it under, in place of the answer's own
  (`replaced/1`). [] for every other request.
  """
  @spec answer_fields(map() | nil) :: [{String.t(), String.t()}]
  def answer_fields(%{draft_call: %{carried?: true}}), do: []

  def answer_fields(%{draft_call: %{kind: :saved}}), do: [{@ran_header, "saved"}, @no_store]

  def answer_fields(%{draft_call: %{reference: reference}}),
    do: [{@ran_header, "draft " <> reference}, @no_store]

  def answer_fields(_auth_info), do: []

  @doc """
  The names (lower case) that `fields`, written on an answer's head by the
  proxy, take the place of: their own, and beside a draft's the fields that
  tell a shared cache otherwise than `Cache-Control` does.
  """
  @spec replaced([{String.t(), String.t()}]) :: [String.t()]
  def replaced(fields) do
    names = Enum.map(fields, &elem(&1, 0))
    if @ran_header in names, do: @cache_fields ++ names, else: [@ran_header | names]
  end

  @doc """
  `auth_info` with why the call's header was refused, for the recording: the
  client is told only that it was (`refused_text/0`).
  """
  @spec put_refusal(map() | nil, String.t()) :: map()
  def put_refusal(auth_info, reason), do: Map.put(auth_info || %{}, :draft_refusal, reason)

  @doc """
  `auth_info` without what `put/2` and `put_refusal/2` left: a keep-alive
  connection's next request is not the draft call the last one was
  (`RequestEnvironment.forget/1`).
  """
  @spec forget(map()) :: map()
  def forget(auth_info), do: Map.drop(auth_info, [:draft_call, :draft_refusal])

  @typedoc "What an exchange's recording says of its draft (`ExchangeMetadata`'s `draft`)."
  @type recorded :: %{
          ran: String.t() | nil,
          request_id: String.t() | nil,
          reference: String.t() | nil,
          base: String.t() | nil,
          token_id: String.t() | nil,
          refused: String.t() | nil
        }

  @doc """
  What the recording keeps of `auth_info`'s draft, nil for a request without
  one: the draft a token named (`put/2`), the calls its steps made
  (`carry/2`) with no token, since none was presented, a request's draft sent
  from the app, or why the header was refused (`put_refusal/2`). `base` is
  "saved" when the drafts lay over what is saved, as a token's do, and nil when
  they lay over what the environment serves.
  """
  @spec recorded(map() | nil) :: recorded() | nil
  def recorded(%{draft_call: %{} = draft}) do
    %{
      ran: if(draft.kind == :saved, do: "saved", else: "draft"),
      request_id: draft.request_id,
      reference: draft.reference,
      base: if(draft.kind == :request, do: "saved"),
      token_id: if(Map.get(draft, :carried?), do: nil, else: draft.token_id),
      refused: nil
    }
  end

  def recorded(%{draft_refusal: reason}), do: %{@nothing_recorded | refused: reason}

  def recorded(%{request_draft: id}) when is_binary(id),
    do: %{@nothing_recorded | ran: "draft", request_id: id, reference: reference(id)}

  def recorded(_auth_info), do: nil

  @doc """
  The draft a recorded token call (`recorded/1`) ran, for the app to send again
  (`Proxy.ReplayExecutor`) with no token: the same drafts over what is saved
  now, or what is saved. nil for a draft that was sent from the app, which lies
  over what its environment serves (`auth_info.request_draft`). Whether the
  sender may run it is the caller's to check.
  """
  @spec again(recorded()) :: draft() | nil
  def again(%{ran: "saved"}), do: unnamed(:saved, nil)

  def again(%{ran: "draft", base: "saved", request_id: id}) when is_binary(id),
    do: unnamed(:request, id)

  def again(_fact), do: nil

  defp unnamed(kind, id) do
    %{
      token_id: nil,
      token_name: nil,
      owner_id: nil,
      kind: kind,
      request_id: id,
      reference: id && reference(id)
    }
  end

  @doc "The draft `put/2` put on `auth_info`, or nil."
  @spec of(map() | nil) :: draft() | nil
  def of(%{draft_call: %{} = draft}), do: draft
  def of(_auth_info), do: nil

  @doc """
  Whether the request runs a draft: one a token named (`put/2`), a request's
  sent from the app (`request_draft`) or unsaved changes (`open_draft`). It is
  refused where its pipelines cannot be decided, as going on would reach the
  upstream with nothing of the draft run.
  """
  @spec runs_draft?(map() | nil) :: boolean()
  def runs_draft?(%{draft_call: %{}}), do: true
  def runs_draft?(%{request_draft: id}) when is_binary(id), do: true
  def runs_draft?(%{open_draft: %{}}), do: true
  def runs_draft?(_auth_info), do: false

  ## The database

  @lookup """
  SELECT t.id, t.tenant_id, t.kind, t.intake_id, t.owner_id, t.name,
         t.expires_at, t.ended_at, t.first_used_at,
         i.status, tn.release_control,
         u.disabled, u.is_super_admin, m.role, m.disabled,
         EXISTS (SELECT 1 FROM pipeline_request_drafts d
                 WHERE d.tenant_id = t.tenant_id AND d.intake_id = t.intake_id)
  FROM pipeline_draft_tokens t
  JOIN tenants tn ON tn.id = t.tenant_id
  JOIN users u ON u.id = t.owner_id
  LEFT JOIN intakes i ON i.id = t.intake_id
  LEFT JOIN user_tenant_memberships m ON m.user_id = t.owner_id AND m.tenant_id = t.tenant_id
  WHERE t.token_hash = $1
  """

  defp read(hash) do
    case Alternera.Repo.query(@lookup, [hash]) do
      {:ok, %{rows: [row | _]}} -> {:ok, row(row)}
      {:ok, %{rows: []}} -> :unknown
      {:error, error} -> unread(inspect(error))
    end
  rescue
    error -> unread(Exception.message(error))
  end

  defp unread(error) do
    Logger.error("Could not read a draft token; the call is refused: #{error}")
    :unavailable
  end

  defp row([
         id,
         tenant_id,
         kind,
         request_id,
         owner_id,
         name,
         expires_at,
         ended_at,
         first_used_at,
         request_status,
         release_control,
         owner_disabled,
         super_admin,
         role,
         member_disabled,
         holds_draft
       ]) do
    %{
      id: Ecto.UUID.load!(id),
      tenant_id: Ecto.UUID.load!(tenant_id),
      kind: kind,
      request_id: request_id && Ecto.UUID.load!(request_id),
      owner_id: Ecto.UUID.load!(owner_id),
      name: name,
      expires_at: utc(expires_at),
      ended_at: ended_at,
      first_used_at: first_used_at,
      request_status: request_status,
      release_control: release_control,
      owner_disabled: owner_disabled,
      super_admin: super_admin,
      role: role,
      member_disabled: member_disabled,
      holds_draft: holds_draft
    }
  end

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(%DateTime{} = at), do: at

  # Written by the first call that finds none, once in a token's life. A
  # failure is logged and the call goes on: the next one writes it.
  defp first_used(row) do
    update =
      "UPDATE pipeline_draft_tokens SET first_used_at = (now() AT TIME ZONE 'utc') " <>
        "WHERE id = $1 AND first_used_at IS NULL"

    case Alternera.Repo.query(update, [Ecto.UUID.dump!(row.id)]) do
      {:ok, %{num_rows: 1}} ->
        Logger.info(
          "Draft token #{row.id} (\"#{row.name}\", user #{row.owner_id}, tenant #{row.tenant_id}) " <>
            "was used for the first time"
        )

      {:ok, _already} ->
        :ok

      {:error, error} ->
        Logger.error("The first use of draft token #{row.id} was not written: #{inspect(error)}")
    end
  rescue
    error ->
      Logger.error(
        "The first use of draft token #{row.id} was not written: #{Exception.message(error)}"
      )
  end
end
