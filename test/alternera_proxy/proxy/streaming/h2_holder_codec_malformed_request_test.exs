defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecMalformedRequestTest do
  @moduledoc """
  An HTTP/2 request was held to RFC 9113 §8.2 / §8.3 only when the codec
  opened its upstream stream. The rules, the mock match and the recording
  all read it before that, and a request a mock answered was never checked
  at all: a value with a trailing space, which an HTTP/1.1 origin trims and
  a rule matches as written, was served. It is refused on arrival now.
  """

  # async: false — the codec runs in other processes and reads the mock
  # through Repo, so the sandbox owner is checked out in shared mode
  # (`checkout_proxy_repos!/0`), which a concurrent test would also share.
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient

  alias AlterneraProxy.Testing.{Test, TestMatcher}

  @protocol_error 0x1

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{})

    {:ok, _mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "GET mock.example /x",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "url",
            "pattern" => "http://mock.example/x",
            "operator" => "equals_without_query",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: "mocked"
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    %{tenant: tenant}
  end

  test "a malformed request is refused even where a mock would answer it", %{tenant: tenant} do
    conn = connect(tenant.id, auth_info: %{})

    conn = send_request(conn, 1, get_headers("mock.example", "/x") ++ [{"x-role", "admin "}])
    assert {{:rst_stream, 1, @protocol_error}, conn} = recv_content_frame(conn)

    conn = send_request(conn, 3, get_headers("mock.example", "/x"))
    assert {_conn, "200", "mocked", _headers} = read_response(conn, 3)
  end
end
