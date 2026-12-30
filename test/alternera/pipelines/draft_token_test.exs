defmodule Alternera.Pipelines.DraftTokenTest do
  @moduledoc """
  A draft token: who makes, sees and ends one, how long it works, and that
  closing its request ends it for good. Then what a door is told about it
  (`Proxy.DraftCall.check/2`).
  """

  use Alternera.DataCase, async: true

  import Alternera.DraftTokenFixtures, except: [make: 3]
  import Alternera.SpecsFixtures, only: [member: 2]

  alias Alternera.Accounts.MemberName
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Intakes.Submissions
  alias Alternera.Pipelines.DraftToken
  alias Alternera.Pipelines.DraftTokens
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.DraftCall
  alias Alternera.TestHelpers

  require Ash.Query

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    developer = member(tenant, "developer")
    pipeline = pipeline!(tenant, "orders.test", [respond("live")])
    request = request!(tenant, admin, [pipeline])

    %{
      tenant: tenant,
      admin: admin,
      developer: developer,
      request: request,
      draft: draft!(request, admin, pipeline, %{}),
      ip: "10.77.#{:rand.uniform(250)}.#{:rand.uniform(250)}"
    }
  end

  defp make(ctx, actor, attrs \\ %{}),
    do: make_for(ctx.tenant, actor, Map.merge(%{intake_id: ctx.request.id}, attrs))

  defp make_for(tenant, actor, attrs),
    do: Alternera.DraftTokenFixtures.make(tenant, actor, attrs)

  defp end_now(record, actor) do
    record
    |> Ash.Changeset.for_update(:end_now, %{}, actor: actor, tenant: record.tenant_id)
    |> Ash.update()
  end

  defp seen_by(ctx, actor), do: Ash.read(DraftToken, actor: actor, tenant: ctx.tenant.id)

  defp check(ctx, token, door \\ %{}) do
    door =
      Map.merge(
        %{tenant_id: ctx.tenant.id, client_ip: ctx.ip, accepted?: true, signed_in?: true},
        door
      )

    [token] |> DraftCall.presented() |> DraftCall.check(door)
  end

  defp transition(ctx, status) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    reason = if status == :declined, do: "not now"
    {:ok, request} = Submissions.transition(request, ctx.admin, status, reason)
    request
  end

  defp discard(ctx), do: Ash.destroy!(ctx.draft, authorize?: false, tenant: ctx.tenant.id)

  defp put_status(ctx, status) do
    Repo.query!("UPDATE intakes SET status = $1 WHERE id = $2", [
      to_string(status),
      Ecto.UUID.dump!(ctx.request.id)
    ])
  end

  # A guest comes in only by an invitation, so the role is written here.
  defp guest(ctx) do
    user = member(ctx.tenant, "log_viewer")
    set_membership(user, ctx.tenant, "role = 'guest'")
    user
  end

  defp days_left(record), do: DateTime.diff(record.expires_at, DateTime.utc_now(), :hour) / 24

  describe "making one" do
    test "the token is given once and only its hash and first characters are stored", ctx do
      assert {:ok, token, record} = make(ctx, ctx.developer)
      assert "alternera_dt_" <> secret = token
      assert byte_size(secret) == 43
      assert record.owner_id == ctx.developer.id
      assert record.token_hint == binary_part(token, 0, 17)

      %{rows: [row]} =
        Repo.query!("SELECT t::text FROM pipeline_draft_tokens t WHERE id = $1", [
          Ecto.UUID.dump!(record.id)
        ])

      refute inspect(row) =~ token
      assert inspect(row) =~ DraftCall.hash(token)
      refute Map.has_key?(stored!(record).__metadata__, :plaintext_token)
    end

    test "it works 7 days unless told otherwise, and 30 at most", ctx do
      assert {:ok, _token, week} = make(ctx, ctx.admin)
      assert_in_delta days_left(week), 7, 0.1
      assert {:ok, _token, month} = make(ctx, ctx.admin, %{days: 30})
      assert_in_delta days_left(month), 30, 0.1

      assert {:error, %Ash.Error.Invalid{}} = make(ctx, ctx.admin, %{days: 31})
      assert {:error, %Ash.Error.Invalid{}} = make(ctx, ctx.admin, %{days: 0})
    end

    test "a person has one per request: a new one ends the one before", ctx do
      {:ok, first, first_record} = make(ctx, ctx.admin)
      {:ok, other, _record} = make(ctx, ctx.developer)
      {:ok, second, _record} = make(ctx, ctx.admin, %{name: "Bruno"})

      assert %{ended_reason: :replaced} = stored!(first_record)
      assert {:refuse, %{status: 403}} = check(ctx, first)
      assert {:ok, %{token_name: "Bruno"}} = check(ctx, second)
      assert {:ok, _draft} = check(ctx, other)
    end

    test "a closed request, and none, get no token", ctx do
      assert {:error, _error} = make(ctx, ctx.admin, %{intake_id: nil})
      put_status(ctx, :submitted)
      transition(ctx, :declined)
      assert {:error, error} = make(ctx, ctx.admin)
      assert Exception.message(error) =~ "cannot be called"
    end

    test "another tenant's request gets no token", ctx do
      other = TestHelpers.create_tenant()
      admin = member(other, "tenant_admin")
      assert {:error, _error} = make_for(other, admin, %{intake_id: ctx.request.id})
    end

    test "what is saved needs release control", ctx do
      assert {:error, error} = make(ctx, ctx.admin, %{kind: :saved, intake_id: nil})
      assert Exception.message(error) =~ "release control is off"

      release_control!(ctx.tenant, true)
      assert {:error, _error} = make(ctx, ctx.admin, %{kind: :saved})
      assert {:ok, token, _record} = make(ctx, ctx.admin, %{kind: :saved, intake_id: nil})
      assert {:ok, %{kind: :saved, request_id: nil, reference: nil}} = check(ctx, token)

      release_control!(ctx.tenant, false)
      assert {:refuse, %{status: 403, reason: reason}} = check(ctx, token)
      assert reason =~ "release control is off"
    end
  end

  test "the list names an owner without a name by no address", ctx do
    {:ok, _token, _record} = make(ctx, ctx.developer)
    Repo.query!("UPDATE users SET name = NULL WHERE id = $1", [Ecto.UUID.dump!(ctx.developer.id)])

    assert {:ok, [%{owner: owner}]} =
             DraftTokens.for_request(ctx.tenant.id, ctx.request.id, ctx.admin)

    assert owner == MemberName.shown(%{id: ctx.developer.id})
  end

  describe "who may" do
    test "a log viewer, a guest, an outsider and an API key neither make nor see one", ctx do
      {:ok, _token, record} = make(ctx, ctx.admin)
      outsider = member(TestHelpers.create_tenant(), "tenant_admin")

      for actor <- [
            member(ctx.tenant, "log_viewer"),
            guest(ctx),
            outsider,
            TestHelpers.member_with_key(ctx.tenant, :tenant_admin)
          ] do
        assert {:error, _forbidden} = make(ctx, actor)
        assert {:ok, []} = seen_by(ctx, actor)
        assert {:error, _forbidden} = end_now(record, actor)
      end

      assert {:ok, [_one]} = seen_by(ctx, ctx.developer)
      assert is_nil(stored!(record).ended_at)
    end

    test "the owner or an admin ends one, another developer does not", ctx do
      {:ok, mine, record} = make(ctx, ctx.developer)
      assert {:error, _forbidden} = end_now(record, member(ctx.tenant, "developer"))
      assert {:ok, _draft} = check(ctx, mine)

      assert {:ok, ended} = end_now(record, ctx.admin)
      assert ended.ended_reason == :by_person
      assert ended.ended_by_id == ctx.admin.id
      assert {:refuse, %{status: 403}} = check(ctx, mine)

      {:ok, _token, again} = make(ctx, ctx.developer)
      assert {:ok, %{ended_reason: :by_person}} = end_now(again, ctx.developer)
    end
  end

  describe "closing the request" do
    for {from, closed, reopened} <- [
          {:submitted, :declined, :submitted},
          {:in_progress, :built, :in_progress}
        ] do
      test "#{closed}: its tokens end, and opening it again does not revive them", ctx do
        {:ok, token, record} = make(ctx, ctx.developer)
        put_status(ctx, unquote(from))
        assert {:ok, _draft} = check(ctx, token)

        # A request is not built while a draft of it is held.
        if unquote(closed) == :built, do: discard(ctx)
        transition(ctx, unquote(closed))
        assert %{ended_reason: :request_closed, ended_at: %DateTime{}} = stored!(record)

        assert %{status: unquote(reopened)} = transition(ctx, unquote(reopened))
        assert {:refuse, %{status: 403, reason: reason}} = check(ctx, token)
        assert reason =~ "was ended"
      end
    end

    test "a status written past the change still refuses", ctx do
      {:ok, token, _record} = make(ctx, ctx.developer)
      put_status(ctx, :built)

      assert {:refuse, %{status: 403, reason: "the token's request is closed"}} =
               check(ctx, token)
    end
  end

  describe "what a door is told" do
    test "a request that holds no draft any more runs nothing", ctx do
      {:ok, token, _record} = make(ctx, ctx.developer)
      discard(ctx)
      assert {:refuse, %{status: 403, reason: reason}} = check(ctx, token)
      assert reason =~ "holds no draft any more"
    end

    test "another tenant's token reads as an unknown one", ctx do
      {:ok, token, _record} = make(ctx, ctx.developer)
      other = TestHelpers.create_tenant()
      assert {:refuse, refusal} = check(ctx, token, %{tenant_id: other.id})
      assert {:refuse, ^refusal} = check(ctx, DraftCall.mint(), %{tenant_id: other.id})
    end

    test "a good token names its request; the first use alone is written", ctx do
      {:ok, token, record} = make(ctx, ctx.developer)
      id = ctx.request.id
      reference = DraftCall.reference(id)

      assert {:ok, %{kind: :request, request_id: ^id, reference: ^reference}} = check(ctx, token)

      assert %{first_used_at: %DateTime{} = first} = stored!(record)
      assert {:ok, _draft} = check(ctx, token)
      assert stored!(record).first_used_at == first
    end

    test "every refusal for the token is one identical 403", ctx do
      {:ok, ended, record} = make(ctx, ctx.admin)
      {:ok, _ended} = end_now(record, ctx.admin)
      {:ok, expired, record} = make(ctx, ctx.admin)
      expire(record)
      {:ok, good, _record} = make(ctx, ctx.developer)
      other = TestHelpers.create_tenant()

      refusals = [
        check(ctx, ""),
        check(ctx, "nonsense"),
        check(ctx, good <> "x"),
        check(ctx, DraftCall.mint()),
        check(ctx, ended),
        check(ctx, expired),
        check(ctx, good, %{accepted?: false}),
        check(ctx, good, %{signed_in?: false}),
        check(ctx, good, %{tenant_id: nil}),
        check(ctx, good, %{tenant_id: other.id}),
        DraftCall.check(DraftCall.presented([good, good]), %{
          tenant_id: ctx.tenant.id,
          client_ip: ctx.ip,
          accepted?: true,
          signed_in?: true
        })
      ]

      for {:refuse, refusal} <- refusals do
        assert Map.delete(refusal, :reason) == %{
                 status: 403,
                 text: "The Alternera-Draft header was not accepted. Nothing was run.",
                 headers: [{"cache-control", "private, no-store"}]
               }

        refute refusal.reason =~ good
      end

      assert length(refusals) == Enum.count(refusals, &match?({:refuse, _}, &1))
      assert {:ok, _draft} = check(ctx, good)
    end

    test "an owner who is no longer a developer or is switched off runs nothing", ctx do
      {:ok, token, _record} = make(ctx, ctx.developer)
      set_membership(ctx.developer, ctx.tenant, "role = 'log_viewer'")
      assert {:refuse, %{status: 403}} = check(ctx, token)
      set_membership(ctx.developer, ctx.tenant, "role = 'developer', disabled = true")
      assert {:refuse, %{status: 403}} = check(ctx, token)
      set_membership(ctx.developer, ctx.tenant, "disabled = false")
      assert {:ok, _draft} = check(ctx, token)

      Repo.query!("UPDATE users SET disabled = true WHERE id = $1", [
        Ecto.UUID.dump!(ctx.developer.id)
      ])

      assert {:refuse, %{status: 403}} = check(ctx, token)
    end

    test "too many bad tokens get 429; sign-in is not touched", ctx do
      {:ok, old, record} = make(ctx, ctx.admin)
      expire(record)

      for _n <- 1..30, do: assert({:refuse, %{status: 403}} = check(ctx, old))

      statuses =
        for _n <- 1..30 do
          {:refuse, refusal} = check(ctx, DraftCall.mint())
          refusal.status
        end

      assert hd(statuses) == 403
      assert List.last(statuses) == 429
      assert {:refuse, %{headers: headers}} = check(ctx, "nonsense")
      assert {"retry-after", seconds} = List.keyfind(headers, "retry-after", 0)
      assert String.to_integer(seconds) > 0

      refute AuthRateLimiter.blocked?(ctx.ip)
    end

    test "a good token works from a blocked address", ctx do
      {:ok, good, _record} = make(ctx, ctx.developer)
      key = AuthRateLimiter.draft_key(ctx.ip)
      for _n <- 1..15, do: AuthRateLimiter.record_failure(key)
      assert AuthRateLimiter.blocked?(key)
      assert {:ok, _draft} = check(ctx, good)
      assert {:refuse, %{status: 429}} = check(ctx, DraftCall.mint())
    end
  end

  test "a token is masked in any text" do
    token = DraftCall.mint()
    assert DraftCall.mask("a=#{token}&b=1") == "a=alternera_dt_[REDACTED]&b=1"
    assert DraftCall.mask([token, "x"]) == ["alternera_dt_[REDACTED]", "x"]
    assert DraftCall.mask("plain") == "plain"
    assert DraftCall.mask({:bad, {"h", token}}) == {:bad, {"h", "alternera_dt_[REDACTED]"}}

    # `inspect/1` writes this one as numbers, so it is masked first.
    refute inspect(DraftCall.mask(<<token::binary, 0, 255>>)) =~
             token |> :binary.bin_to_list() |> Enum.join(", ")
  end

  defp expire(record) do
    Repo.query!(
      "UPDATE pipeline_draft_tokens SET expires_at = now() - interval '1 minute' WHERE id = $1",
      [
        Ecto.UUID.dump!(record.id)
      ]
    )
  end

  defp set_membership(user, tenant, set) do
    assert {:ok, [_one]} =
             UserTenantMembership
             |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
             |> Ash.read(authorize?: false)

    Repo.query!(
      "UPDATE user_tenant_memberships SET #{set} WHERE user_id = $1 AND tenant_id = $2",
      [Ecto.UUID.dump!(user.id), Ecto.UUID.dump!(tenant.id)]
    )
  end
end
