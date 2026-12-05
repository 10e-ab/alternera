defmodule Alternera.Proxy.Streaming.H2PendingDecisionHeldTest do
  @moduledoc """
  A client reset while a held body's rules or steps run on the HTTP/2
  codec (`H2HolderCodec.start_phase/7`) gives the body's claim on the
  held-bytes budget back once: nothing is left counted. The rest of the
  pending phases are tested async in `H2PendingDecisionTest`.
  """
  # async: false — each test reads the instance's whole held-bytes budget
  # (`HeldBytesBudget.stats/0`, `claimants/0`), which every test that holds
  # a body claims from.
  use ExUnit.Case, async: false

  import Alternera.H2PendingDecisionHelpers
  import Alternera.H2TestClient

  alias Alternera.Proxy.HeldBytesBudget

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    # The `H2PendingSleeper` steps this test's streams run report to it.
    Alternera.ScopedEnv.put_test_override(:h2_pending_decision_gate, self())
    test_pid = self()
    on_exit(fn -> stop_own_holders(test_pid) end)
    tenant = Alternera.TestHelpers.create_tenant()
    pipeline = slow_pipeline(tenant)

    {:ok, tenant: tenant, pipeline: pipeline, authority: "127.0.0.1:#{start_echo_upstream()}"}
  end

  test "a client reset while a held body's rules run releases the stream", ctx do
    tenant = body_matching_tenant()
    slow_pipeline(tenant, [path_slow(), body_held()])
    conn = connect(tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    # The decision on the head is done; the body's pass is sleeping.
    release(await_sleeper())
    sleeper = await_sleeper()
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The pass's late outcome is dropped and the connection serves on.
    release_and_await_end(sleeper)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats()
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a client reset while a held body's steps run releases its hold", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :request_body, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    sleeper = await_sleeper()
    # The body's claim is kept while its steps run.
    assert HeldBytesBudget.claimants() != []
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    assert HeldBytesBudget.claimants() == []

    # The steps' late outcome is dropped and the connection serves on.
    release_and_await_end(sleeper)
    assert HeldBytesBudget.claimants() == []
    # Given back once: nothing is left counted (a second release is a no-op).
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats()
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end
end
