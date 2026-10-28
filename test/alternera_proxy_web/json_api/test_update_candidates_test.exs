defmodule AlterneraProxyWeb.JsonApi.TestUpdateCandidatesTest do
  @moduledoc """
  The dismissal round-trip on the JSON:API:

    * `GET  /api/tenants/:tenant_id/test-update-candidates/dismissed/:test_id`
    * `POST /api/tenants/:tenant_id/test-update-candidates/:id/restore`

  Both answer with `Review.dismissed_view/1`, never the candidate's diff.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.CandidateSweeper
  alias AlterneraProxy.Testing.DismissedChanges
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestUpdateCandidate

  setup do
    tenant = create_tenant()

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"name":"Alice"}),
        response_content_type: "application/json"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    candidate =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        test_id: mock.id,
        exchange_id: Uniq.UUID.uuid7(),
        similarity_score: 0.9,
        diff_summary: %{
          "content_type" => "json",
          "fingerprint" => %{
            "kind" => "exchange",
            "mock" => DismissedChanges.mock_digest(mock),
            "paths" => [],
            "values" => %{"$.name" => 1},
            "shape" => nil,
            "headers" => %{},
            "status" => nil
          }
        },
        response_diff: "  {\n- \"name\": \"Alice\"\n+ \"name\": \"Secret Bob\"\n  }",
        headers_diff: %{},
        status_code_changed: false,
        detected_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
      |> TestUpdateCandidate.dismiss_update!(%{dismissed_reason: "User dismissed"},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, tenant: tenant, mock: mock, candidate: candidate}
  end

  defp key_conn(conn, tenant, member_role, key_role) do
    user = create_user()
    create_membership(user, tenant, to_string(member_role))

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "Key #{System.unique_integer([:positive])}",
          role: key_role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn
    |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp list(conn, tenant, mock),
    do: get(conn, "/api/tenants/#{tenant.id}/test-update-candidates/dismissed/#{mock.id}")

  defp restore(conn, tenant, candidate),
    do: post(conn, "/api/tenants/#{tenant.id}/test-update-candidates/#{candidate.id}/restore")

  test "lists the dismissals without any recorded value", %{
    conn: conn,
    tenant: tenant,
    mock: mock,
    candidate: candidate
  } do
    conn = key_conn(conn, tenant, :log_viewer, :log_viewer)

    assert [item] = conn |> list(tenant, mock) |> json_response(200)
    assert item["id"] == candidate.id
    assert item["comparison"] == "update"
    assert item["changes"] == ["body"]
    assert item["dismissed_reason"] == "User dismissed"
    refute Jason.encode!(item) =~ "Secret Bob"
  end

  test "restores a dismissal", %{conn: conn, tenant: tenant, mock: mock, candidate: candidate} do
    conn = key_conn(conn, tenant, :test_admin, :test_admin)

    assert json = conn |> restore(tenant, candidate) |> json_response(201)
    assert json["id"] == candidate.id
    assert json["state"] == "pending"

    reloaded = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
    assert is_nil(reloaded.dismissed_at)

    assert [] =
             build_conn()
             |> key_conn(tenant, :test_admin, :test_admin)
             |> list(tenant, mock)
             |> json_response(200)
  end

  test "a log viewer, or a key below test admin, may not restore", %{
    conn: conn,
    tenant: tenant,
    candidate: candidate
  } do
    viewer = conn |> key_conn(tenant, :log_viewer, :log_viewer) |> restore(tenant, candidate)
    assert viewer.status == 403

    narrowed =
      build_conn() |> key_conn(tenant, :tenant_admin, :log_viewer) |> restore(tenant, candidate)

    assert narrowed.status == 403

    reloaded = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
    refute is_nil(reloaded.dismissed_at)
  end

  test "a candidate ignore rules dismissed is refused as covered_by_rules", %{
    conn: conn,
    tenant: tenant,
    mock: mock
  } do
    swept =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        test_id: mock.id,
        exchange_id: Uniq.UUID.uuid7(),
        similarity_score: 0.9,
        diff_summary: %{"content_type" => "json"},
        detected_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
      |> TestUpdateCandidate.dismiss_update!(
        %{dismissed_reason: CandidateSweeper.dismissed_reason()},
        tenant: tenant.id,
        authorize?: false
      )

    response = conn |> key_conn(tenant, :test_admin, :test_admin) |> restore(tenant, swept)
    assert %{"errors" => [%{"code" => "covered_by_rules"}]} = json_response(response, 409)
  end

  test "restoring twice is refused", %{conn: conn, tenant: tenant, candidate: candidate} do
    conn = key_conn(conn, tenant, :tenant_admin, :tenant_admin)

    assert conn |> restore(tenant, candidate) |> json_response(201)

    again =
      build_conn() |> key_conn(tenant, :tenant_admin, :tenant_admin) |> restore(tenant, candidate)

    assert %{"errors" => [%{"code" => "not_dismissed"}]} = json_response(again, 409)
  end
end
