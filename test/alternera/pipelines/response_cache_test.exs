defmodule Alternera.Pipelines.ResponseCacheTest do
  @moduledoc """
  The response cache at the runner (spec 062 S3): the cascade looks the
  key up where the upstream would be called; a hit answers as the
  pipeline's own answer, recorded as the cache's; a miss leaves a fill the
  response head accepts or refuses (FR-030, A3), which the door stores
  with `Store.ResponseFill`.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store.ResponseFill

  @request %{
    id: "r1",
    method: "GET",
    host: "h",
    url: "http://h/rates",
    path: "/rates",
    headers: %{}
  }

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  defp pipeline(tenant, extra \\ %{}, sections \\ %{}) do
    cache =
      Map.merge(
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{},
          "id" => "rc",
          "steps" => [%{"id" => "up", "type" => "upstream"}]
        },
        extra
      )

    sections = Map.merge(%{"implementation" => [cache]}, sections)

    %{id: "p", name: "p", tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "p"}))
  end

  # The request side as the evaluator runs it: the cascade, then its end.
  defp request_side(p, request \\ @request) do
    {result, _log} =
      with_log(fn ->
        {message, applied, _continue?} = Runner.cascade_step(p, request)
        Runner.finish_cascade(message, [applied])
      end)

    result
  end

  defp response(status \\ 200, headers \\ %{"content-type" => "application/json"}),
    do: %{status: status, headers: headers, body: <<>>}

  # The response head, then the door storing the body for each fill.
  defp fill(p, request, response, body) do
    exchange = Runner.exchange(request)
    result = Runner.run_response([p], response, exchange)

    for fill <- Runner.response_fills(result.exchange) do
      ResponseFill.store(fill, %{
        status: response.status,
        headers: [{"Content-Type", "application/json"}, {"X-Upstream", "1"}],
        body: body,
        trailers: []
      })
    end

    result
  end

  defp cache_outcome(applied),
    do: applied |> List.last() |> Map.get(:step_outcomes) |> Enum.find(&(&1[:type] == :cache))

  test "a miss leaves a fill; the stored response answers the next request", %{tenant: t} do
    p = pipeline(t)

    {request, [applied]} = request_side(p)
    refute Map.has_key?(request, :pipeline_result)
    assert %{outcome: :miss, cache: %{status: "miss"}} = cache_outcome([applied])

    result = fill(p, request, response(), ~s({"rate":1}))
    assert [] = Runner.response_fills(Runner.exchange(request))
    assert result.status == :cont

    {request2, [applied2]} = request_side(p)

    assert %{status: :respond, own: true, answered_by: "cache", answer: answer} =
             request2.pipeline_result

    assert answer.status == 200
    assert answer.body == ~s({"rate":1})
    assert {"Content-Type", "application/json"} in answer.headers
    assert {"X-Upstream", "1"} in answer.headers
    assert {"Age", _age} = List.keyfind(answer.headers, "Age", 0)
    assert %{outcome: :hit} = cache_outcome([applied2])
  end

  test "the method, Authorization and Accept-Encoding take part", %{tenant: t} do
    p = pipeline(t)
    {request, _} = request_side(p)
    fill(p, request, response(), "gz")

    assert {%{pipeline_result: %{status: :respond}}, _} = request_side(p)

    {post, [applied]} = request_side(p, %{@request | method: "POST"})
    refute Map.has_key?(post, :pipeline_result)
    assert %{cache: %{reason: "method"}} = cache_outcome([applied])

    {authed, [applied]} = request_side(p, %{@request | headers: %{"Authorization" => "Bearer x"}})
    refute Map.has_key?(authed, :pipeline_result)
    assert %{cache: %{reason: "authorization"}} = cache_outcome([applied])

    {gzip, [applied]} = request_side(p, %{@request | headers: %{"Accept-Encoding" => "gzip"}})
    refute Map.has_key?(gzip, :pipeline_result)
    assert %{outcome: :miss} = cache_outcome([applied])

    # HEAD is not answered from the GET's entry: the default key holds the method.
    {head, _} = request_side(p, %{@request | method: "HEAD"})
    refute Map.has_key?(head, :pipeline_result)
  end

  test "a HEAD never stores an entry; under a key without the method it reads the GET's",
       %{tenant: t} do
    p = pipeline(t, %{"key" => "${path}"})
    head = %{@request | method: "HEAD"}

    {head_request, [applied]} = request_side(p, head)
    refute Map.has_key?(head_request, :pipeline_result)
    assert %{cache: %{reason: "head"}} = cache_outcome([applied])
    assert Runner.response_fills(Runner.exchange(head_request)) == []

    # The GET still misses and fills; then the HEAD is answered from it.
    {get, [applied]} = request_side(p)
    assert %{outcome: :miss} = cache_outcome([applied])
    fill(p, get, response(), "full body")
    assert {%{pipeline_result: %{answered_by: "cache"}}, _} = request_side(p, head)
  end

  test "the default key holds the host: two hosts never share an entry", %{tenant: t} do
    p = pipeline(t)
    {a, _} = request_side(p, %{@request | host: "a.example"})
    fill(p, a, response(), "from a")

    {b, [applied]} = request_side(p, %{@request | host: "b.example"})
    refute Map.has_key?(b, :pipeline_result)
    assert %{outcome: :miss} = cache_outcome([applied])
    Runner.abandon_response_fills(Runner.exchange(b))

    assert {%{pipeline_result: %{answer: %{body: "from a"}}}, _} =
             request_side(p, %{@request | host: "a.example"})
  end

  test "the default key holds the port and the scheme: two origins of one host never share",
       %{tenant: t} do
    p = pipeline(t)
    at = fn scheme, port -> %{@request | url: "#{scheme}://h:#{port}/rates"} end

    {a, _} = request_side(p, Map.merge(at.("http", 10_007), %{scheme: "http", port: 10_007}))
    fill(p, a, response(), "from 10007")

    for {scheme, port} <- [{"http", 9999}, {"https", 10_007}] do
      request = Map.merge(at.(scheme, port), %{scheme: scheme, port: port})
      {other, [applied]} = request_side(p, request)
      refute Map.has_key?(other, :pipeline_result), "#{scheme} #{port} read 10007's entry"
      assert %{outcome: :miss} = cache_outcome([applied])
      Runner.abandon_response_fills(Runner.exchange(other))
    end

    assert {%{pipeline_result: %{answer: %{body: "from 10007"}}}, _} =
             request_side(p, Map.merge(at.("http", 10_007), %{scheme: "http", port: 10_007}))
  end

  test "a key the container sets is kept as it is: without the port, ports share",
       %{tenant: t} do
    p = pipeline(t, %{"key" => "${method} ${host} ${path}"})

    {a, _} = request_side(p, %{@request | url: "http://h:10007/rates"} |> Map.put(:port, 10_007))
    fill(p, a, response(), "from 10007")

    assert {%{pipeline_result: %{answer: %{body: "from 10007"}}}, _} =
             request_side(p, %{@request | url: "http://h:9999/rates"} |> Map.put(:port, 9999))
  end

  describe "a Store invalidate naming the response cache" do
    # The invalidate runs in Before when the request asks for
    # it, before the cascade reaches the cache.
    defp invalidating(tenant, cache \\ %{}) do
      drop = %{
        "id" => "drop",
        "plugin" => "store",
        "settings" => %{
          "operation" => "invalidate",
          "cache" => "rc",
          "inputs" => %{"method" => "GET"},
          "targets" => [
            %{"output" => "deleted", "to" => %{"in" => "vars", "name" => "gone"}},
            %{"output" => "key", "to" => %{"in" => "vars", "name" => "key"}}
          ]
        }
      }

      choice = %{
        "type" => "choice",
        "id" => "dropping",
        "branches" => [
          %{
            "when" => [%{"type" => "header", "name" => "x-drop", "operator" => "exists"}],
            "steps" => [drop]
          }
        ]
      }

      pipeline(tenant, cache, %{"before" => [choice]})
    end

    defp with_headers(headers), do: %{@request | headers: headers}

    defp filled(p, headers, body) do
      {request, _} = request_side(p, with_headers(headers))
      fill(p, request, response(), body)

      assert {%{pipeline_result: %{answered_by: "cache"}}, _} =
               request_side(p, with_headers(headers))
    end

    test "removes the entry of every Accept-Encoding", %{tenant: t} do
      p = invalidating(t)
      filled(p, %{}, "plain")
      filled(p, %{"Accept-Encoding" => "gzip, br"}, "compressed")

      {dropped, _} = request_side(p, %{@request | method: "POST", headers: %{"x-drop" => "1"}})
      assert %{"gone" => true, "key" => "GET http h 80 /rates?"} = dropped.pipeline_vars
      Runner.abandon_response_fills(Runner.exchange(dropped))

      for headers <- [%{}, %{"Accept-Encoding" => "gzip, br"}] do
        {request, [applied]} = request_side(p, with_headers(headers))
        refute Map.has_key?(request, :pipeline_result), "#{inspect(headers)} still answered"
        assert %{outcome: :miss} = cache_outcome([applied])
        Runner.abandon_response_fills(Runner.exchange(request))
      end
    end

    test "leaves another key's entries", %{tenant: t} do
      p = invalidating(t)
      filled(p, %{}, "plain")

      other = %{@request | path: "/other", url: "http://h/other", headers: %{"x-drop" => "1"}}
      {dropped, _} = request_side(p, %{other | method: "POST"})
      assert %{"gone" => false, "key" => "GET http h 80 /other?"} = dropped.pipeline_vars
      Runner.abandon_response_fills(Runner.exchange(dropped))

      assert {%{pipeline_result: %{answer: %{body: "plain"}}}, _} = request_side(p)
    end

    test "uses a key the container sets", %{tenant: t} do
      p = invalidating(t, %{"key" => "${method} ${path}", "store" => "responses"})
      filled(p, %{"Accept-Encoding" => "gzip"}, "compressed")

      {dropped, _} = request_side(p, %{@request | method: "POST", headers: %{"x-drop" => "1"}})
      assert %{"gone" => true, "key" => "GET /rates"} = dropped.pipeline_vars
      Runner.abandon_response_fills(Runner.exchange(dropped))
    end
  end

  # A reverse site's sign-in removes the credential header before the
  # pipeline runs (and a certificate or address sign-in has none): the
  # signed-in client is what makes the request an authorized one.
  test "a request a reverse site signed in is not looked up", %{tenant: t} do
    p = pipeline(t)

    for method <- [:api_key, :jwt, :client_certificate, :client_address] do
      signed_in =
        Map.put(@request, :auth_info, %{
          method: method,
          client_id: "c-#{method}",
          signed_in_at_site: true
        })

      {request, [applied]} = request_side(p, signed_in)
      refute Map.has_key?(request, :pipeline_result)
      assert %{cache: %{reason: "authorization"}} = cache_outcome([applied])
      assert Runner.response_fills(Runner.exchange(request)) == []
    end

    # A forward-door client's sign-in is to the proxy, not the upstream.
    forward = Map.put(@request, :auth_info, %{method: "basic", client_id: "c"})
    {_request, [applied]} = request_side(p, forward)
    assert %{outcome: :miss} = cache_outcome([applied])

    # With Cache authorized requests on it is looked up.
    p = pipeline(t, %{"response" => %{"cache_authorized" => true}})

    signed_in =
      Map.put(%{@request | path: "/other", url: "http://h/other"}, :auth_info, %{
        method: :api_key,
        client_id: "c",
        signed_in_at_site: true
      })

    {_request, [applied]} = request_side(p, signed_in)
    assert %{outcome: :miss} = cache_outcome([applied])
  end

  test "an authorized request is cached when the container allows it", %{tenant: t} do
    p = pipeline(t, %{"response" => %{"cache_authorized" => true}})
    request = %{@request | headers: %{"Authorization" => "Bearer x"}}
    {filled, _} = request_side(p, request)
    fill(p, filled, response(), "ok")
    assert {%{pipeline_result: %{answered_by: "cache"}}, _} = request_side(p, request)
  end

  test "the response rules refuse a status, Set-Cookie, 206 and an event stream", %{tenant: t} do
    p = pipeline(t)

    for {resp, reason} <- [
          {response(500), "status"},
          {response(206), "partial_content"},
          {response(200, %{"set-cookie" => "s=1"}), "set_cookie"},
          {response(200, %{"content-type" => "text/event-stream"}), "event_stream"}
        ] do
      own = %{@request | path: "/#{reason}", url: "http://h/#{reason}"}
      {request, _} = request_side(p, own)
      result = fill(p, request, resp, "x")

      assert Enum.any?(
               List.flatten(result.outcomes),
               &match?(%{type: :cache, cache: %{reason: ^reason}}, &1)
             ),
             "#{reason}: #{inspect(result.outcomes)}"

      assert Runner.response_fills(result.exchange) == []
      assert {request2, _} = request_side(p, own)
      refute Map.has_key?(request2, :pipeline_result)
      Runner.abandon_response_fills(Runner.exchange(request2))
    end
  end

  test "status_header adds X-Cache-Status on a miss and a hit, spelt alike", %{tenant: t} do
    p = pipeline(t, %{"response" => %{"status_header" => true}})
    {request, _} = request_side(p)
    result = fill(p, request, response(), "ok")
    assert result.message.headers["x-cache-status"] == "miss"

    {hit, _} = request_side(p)
    assert {"x-cache-status", "hit"} in hit.pipeline_result.answer.headers
  end

  describe "status_header on a response the cache did not keep" do
    defp cache_status(p, request, response) do
      {request, _} = request_side(p, request)
      result = fill(p, request, response, "x")
      Runner.abandon_response_fills(result.exchange)
      HeaderUtils.get_header_case_insensitive(result.message.headers, "x-cache-status")
    end

    setup %{tenant: t} do
      %{p: pipeline(t, %{"response" => %{"status_header" => true}})}
    end

    test "a refused response says bypass", %{p: p} do
      own = %{@request | path: "/refused", url: "http://h/refused"}
      assert cache_status(p, own, response(500)) == "bypass"
      assert cache_status(p, own, response(200, %{"set-cookie" => "s=1"})) == "bypass"
    end

    test "a request it does not look up says bypass", %{p: p} do
      own = %{@request | headers: Map.put(@request.headers, "authorization", "Bearer x")}
      assert cache_status(p, own, response()) == "bypass"
    end

    test "a method it never keeps gets none", %{p: p} do
      assert cache_status(p, %{@request | method: "POST"}, response()) == nil
    end
  end

  test "a body over the limit is not kept", %{tenant: t} do
    p = pipeline(t, %{"limits" => %{"max_body_bytes" => 3}})
    {request, _} = request_side(p)
    exchange = Runner.exchange(request)
    result = Runner.run_response([p], response(), exchange)
    [fill] = Runner.response_fills(result.exchange)

    assert ResponseFill.store(fill, %{status: 200, headers: [], body: "four", trailers: []}) ==
             {:bypass, "too_large"}

    assert {request2, _} = request_side(p)
    refute Map.has_key?(request2, :pipeline_result)
  end

  test "a container's body limit never raises the tenant's (Q11)" do
    tenant = Alternera.TestHelpers.create_tenant(%{cache_max_body_bytes: 3})
    p = pipeline(tenant.id, %{"limits" => %{"max_body_bytes" => 1_000}})
    {request, _} = request_side(p)
    result = Runner.run_response([p], response(), Runner.exchange(request))
    [fill] = Runner.response_fills(result.exchange)

    assert ResponseFill.store(fill, %{status: 200, headers: [], body: "four", trailers: []}) ==
             {:bypass, "too_large"}
  end

  test "a dry run looks up and never fills", %{tenant: t} do
    p = pipeline(t)
    {request, [applied]} = request_side(p, Map.put(@request, :pipeline_dry_run, true))
    assert %{cache: %{reason: "dry_run"}} = cache_outcome([applied])
    assert Runner.response_fills(Runner.exchange(request)) == []
  end

  test "a disabled cache calls the upstream uncached", %{tenant: t} do
    p = pipeline(t, %{"enabled" => false})
    {request, [applied]} = request_side(p)
    refute Map.has_key?(request, :pipeline_result)
    refute Enum.any?(applied.step_outcomes, &(&1[:type] == :cache))
  end
end
