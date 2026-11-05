defmodule AlterneraProxy.Plugins.CallerFactsTest do
  @moduledoc """
  The signed-in caller as a request fact (`Plugin.Variables.request_fact/2`,
  `:caller`): `${caller.<field>}` in a template and `req.caller` in a script
  read the caller of the request's `auth_info`, on the request and, from
  the request as forwarded, on the response; an anonymous caller reads
  empty and nil.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  @request %{
    method: "GET",
    host: "h",
    path: "/orders",
    url: "http://h/orders",
    headers: %{},
    request_id: "req-7",
    client_ip: "10.0.0.9"
  }

  @api_key_caller %{
    method: :api_key,
    proxy_user_id: "0192-user",
    display_name: "Orders app",
    tenant_id: "t",
    api_key_id: "0192-key",
    groups: ["partners", "billing"]
  }

  @token_caller %{
    method: :jwt,
    proxy_user_id: nil,
    display_name: "svc-7",
    tenant_id: "t",
    trusted_issuer_id: "0192-issuer",
    token_iss: "https://login.example.com/",
    subject: "svc-7",
    scopes: ["orders:read", "orders:write"],
    groups: ["robots"]
  }

  @template "${caller.id}|${caller.name}|${caller.method}|${caller.subject}|" <>
              "${caller.issuer}|${caller.groups}|${caller.scopes}|${caller.nope}"

  defp script(source, target),
    do: %{
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "target" => target}
    }

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp var(name), do: %{"in" => "vars", "name" => name}

  defp pipeline(sections) do
    %{id: "p", name: "p", tenant_id: "t", priority: 100, continue: false}
    |> Map.merge(
      Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"})
    )
  end

  defp signed_in(auth_info), do: Map.put(@request, :auth_info, auth_info)

  test "a proxy user's caller fills the template, and fields it lacks read empty" do
    p = pipeline(%{on_receive: [set("X-Caller", @template)]})

    %{message: request} = Runner.run_request(p, signed_in(@api_key_caller))

    assert request.headers["X-Caller"] ==
             "0192-user|Orders app|api_key|||partners,billing||"
  end

  test "a token caller mapped to no proxy user names its subject, issuer and scopes" do
    p = pipeline(%{on_receive: [set("X-Caller", @template)]})

    %{message: request} = Runner.run_request(p, signed_in(@token_caller))

    assert request.headers["X-Caller"] ==
             "|svc-7|jwt|svc-7|https://login.example.com/|robots|orders:read,orders:write|"
  end

  test "a script reads the caller as a table, lists as sequences" do
    source = """
    local c = req.caller
    return c.id .. '|' .. c.method .. '|' .. c.groups[2] .. '|' .. tostring(c.scopes == nil)
    """

    p = pipeline(%{on_receive: [script(source, var("seen"))]})

    %{message: request} = Runner.run_request(p, signed_in(@api_key_caller))
    assert request.pipeline_vars["seen"] == "0192-user|api_key|billing|true"
  end

  test "the caller key tells callers apart, one per proxy user or issuer and subject" do
    p =
      pipeline(%{
        on_receive: [
          script("return req.caller.key", var("key")),
          set("X-Caller-Key", "${caller.key}")
        ]
      })

    for {auth_info, key} <- [
          {@api_key_caller, "user:0192-user"},
          {%{@api_key_caller | method: :client_certificate}, "user:0192-user"},
          {@token_caller, "subject:0192-issuer:svc-7"}
        ] do
      %{message: request} = Runner.run_request(p, signed_in(auth_info))
      assert request.headers["X-Caller-Key"] == key
      assert request.pipeline_vars["key"] == key
    end
  end

  test "an anonymous caller reads empty in a template and nil in a script" do
    p =
      pipeline(%{
        on_receive: [
          script("return tostring(req.caller == nil)", var("none")),
          set("X-Caller", "[${caller.id}${caller.method}${caller.key}]")
        ]
      })

    # A reverse site that signed no one in: the connection's auth_info.
    for auth_info <- [nil, %{method: :reverse_site}, %{method: :jwt, subject: nil}] do
      %{message: request} = Runner.run_request(p, Map.put(@request, :auth_info, auth_info))
      assert request.pipeline_vars["none"] == "true"
      assert request.headers["X-Caller"] == "[]"
    end
  end

  test "on the response a Rewrite and a Respond read the caller of the request" do
    p = pipeline(%{on_send: [set("X-Caller", "${caller.id}|${caller.groups}")]})

    %{message: forwarded} = Runner.run_request(p, signed_in(@api_key_caller))
    exchange = Runner.exchange(forwarded)
    response = %{status: 200, headers: %{"content-type" => "text/plain"}}

    assert %{message: %{headers: headers}} = Runner.run_response([p], response, exchange)
    assert headers["X-Caller"] == "0192-user|partners,billing"

    respond =
      pipeline(%{
        on_send: [
          %{"plugin" => "respond", "settings" => %{"status" => 200, "body" => "${caller.name}"}}
        ]
      })

    %{message: forwarded} = Runner.run_request(respond, signed_in(@api_key_caller))

    assert %{answer: %{body: "Orders app"}} =
             Runner.run_response([respond], response, Runner.exchange(forwarded))
  end
end
