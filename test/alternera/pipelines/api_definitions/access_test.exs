defmodule Alternera.Pipelines.ApiDefinitions.AccessTest do
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.ApiDefinitions.Access
  alias Alternera.Pipelines.YamlSource

  @monitor "6f1c3c1e-0000-4000-8000-000000000001"
  @admin "6f1c3c1e-0000-4000-8000-000000000002"

  defp document do
    %{
      "openapi" => "3.0.3",
      "info" => %{"title" => "Shop", "version" => "1"},
      "paths" => %{
        "/users" => %{
          "get" => %{"security" => [%{"oauth" => ["users:read"]}, %{"oauth" => ["admin"]}]},
          "put" => %{"security" => [%{"oauth" => ["users:write"]}]}
        },
        "/users/me" => %{"get" => %{"security" => []}},
        "/users/{id}" => %{
          "get" => %{"security" => [%{"oauth" => ["admin"]}]},
          "delete" => %{"security" => [%{"oauth" => ["admin"]}]}
        },
        "/profile" => %{"get" => %{"security" => [%{"oauth" => []}]}},
        "/health" => %{"get" => %{"security" => [%{"oauth" => ["health:read"]}]}},
        "/admin" => %{"post" => %{"security" => [%{"oauth" => ["admin", "audit"]}]}},
        "/docs" => %{"get" => %{}}
      },
      "components" => %{"securitySchemes" => %{"oauth" => %{"type" => "oauth2", "flows" => %{}}}}
    }
  end

  defp entry(holders \\ %{}) do
    Access.entry(
      %{
        id: "api-1",
        name: "shop",
        base_path: "/shop",
        document: document(),
        scope_holders: holders
      },
      ["api.example.com"]
    )
  end

  defp request(method, path, auth_info \\ nil) do
    %{host: "api.example.com", method: method, path: path, auth_info: auth_info}
  end

  defp client(id, groups \\ [], scopes \\ []),
    do: %{client_id: id, groups: groups, scopes: scopes}

  describe "requirements/1" do
    test "any one requirement is enough; one asking for nothing opens it" do
      assert Access.requirements([%{"a" => ["x"]}, %{"b" => ["y", "z"]}]) == [["x"], ["y", "z"]]
      assert Access.requirements([%{"a" => ["x"]}, %{}]) == :open
      assert Access.requirements([]) == :open
      assert Access.requirements(nil) == :open
    end

    test "a scheme named with no scopes asks for a signed-in client, not nothing" do
      assert Access.requirements([%{"bearerAuth" => []}]) == [[]]
      assert Access.requirements([%{"bearerAuth" => []}, %{"oauth" => ["x"]}]) == [[], ["x"]]
    end
  end

  describe "decide/2" do
    test "a request to another host or outside the base path is not the API's" do
      assert Access.decide([entry()], %{request("GET", "/users") | host: "other.example.com"}) ==
               :pass

      assert Access.decide([entry()], request("GET", "/elsewhere/users")) == :pass
    end

    test "an undocumented path or method is refused 403" do
      assert {:refuse, %{type: "forbidden", status: 403}} =
               Access.decide([entry()], request("GET", "/shop/orders", client(@admin)))

      assert {:refuse, %{type: "forbidden"}} =
               Access.decide([entry()], request("DELETE", "/shop/users", client(@admin)))
    end

    test "an open operation passes without a client" do
      assert Access.decide([entry()], request("GET", "/shop/users/me")) == :pass
      assert Access.decide([entry()], request("GET", "/shop/docs")) == :pass
    end

    test "a literal path wins over a template" do
      # /users/me is open, /users/{id} asks for admin.
      assert Access.decide([entry()], request("GET", "/shop/users/me")) == :pass

      assert {:refuse, %{type: "unauthenticated", status: 401}} =
               Access.decide([entry()], request("GET", "/shop/users/42"))
    end

    test "no client is 401, a client without the scope 403" do
      assert {:refuse, %{type: "unauthenticated", status: 401}} =
               Access.decide([entry()], request("GET", "/shop/users"))

      assert {:refuse, %{type: "forbidden", status: 403}} =
               Access.decide([entry()], request("GET", "/shop/users", client(@admin)))
    end

    test "a monitor in a group holding health:read reaches health and nothing else" do
      holders = %{"health:read" => %{"groups" => ["monitoring"], "clients" => []}}
      monitor = client(@monitor, ["monitoring"])

      assert {:granted, %{id: "api-1"}} =
               Access.decide([entry(holders)], request("GET", "/shop/health", monitor))

      assert {:refuse, %{type: "forbidden"}} =
               Access.decide([entry(holders)], request("GET", "/shop/users", monitor))
    end

    test "GET users but not PUT users" do
      holders = %{"users:read" => %{"groups" => [], "clients" => [@admin]}}
      reader = client(@admin)

      assert {:granted, _} =
               Access.decide([entry(holders)], request("GET", "/shop/users", reader))

      assert {:refuse, %{type: "forbidden"}} =
               Access.decide([entry(holders)], request("PUT", "/shop/users", reader))
    end

    test "any of several scopes, and a token's own scopes count" do
      assert {:granted, _} =
               Access.decide(
                 [entry()],
                 request("GET", "/shop/users", client(@admin, [], ["admin"]))
               )
    end

    test "a requirement of two scopes needs both" do
      holders = %{"admin" => %{"groups" => ["ops"], "clients" => []}}

      assert {:refuse, %{type: "forbidden"}} =
               Access.decide(
                 [entry(holders)],
                 request("POST", "/shop/admin", client(@admin, ["ops"]))
               )

      assert {:granted, _} =
               Access.decide(
                 [entry(holders)],
                 request("POST", "/shop/admin", client(@admin, ["ops"], ["audit"]))
               )
    end

    test "HEAD follows GET, OPTIONS at a known path passes, query is ignored" do
      holders = %{"health:read" => %{"groups" => ["monitoring"], "clients" => []}}
      monitor = client(@monitor, ["monitoring"])

      assert {:granted, _} =
               Access.decide([entry(holders)], request("HEAD", "/shop/health", monitor))

      assert Access.decide([entry()], request("OPTIONS", "/shop/users")) == :pass
      assert Access.decide([entry()], request("GET", "/shop/users/me?x=1")) == :pass
    end

    test "the longest base path at a host decides" do
      inner =
        Access.entry(
          %{id: "api-2", name: "inner", base_path: "/shop/v2", document: %{"paths" => %{}}},
          ["api.example.com"]
        )

      assert {:refuse, %{message: "API inner: " <> _}} =
               Access.decide([entry(), inner], request("GET", "/shop/v2/users/me"))
    end

    test "a wildcard host and a port" do
      wild =
        Access.entry(
          %{id: "api-3", name: "w", base_path: nil, document: document()},
          ["*.example.com"]
        )

      assert {:refuse, _} =
               Access.decide([wild], %{request("GET", "/orders") | host: "a.example.com:8443"})

      assert Access.decide([wild], %{request("GET", "/orders") | host: "example.org"}) == :pass

      # Any depth, as the site lookup reads `*.example.com`; the bare
      # domain is not under it, for the site nor the API.
      assert {:refuse, _} =
               Access.decide([wild], %{request("GET", "/orders") | host: "a.b.example.com"})

      assert Access.decide([wild], %{request("GET", "/orders") | host: "example.com"}) == :pass
    end

    test "a host with a trailing dot is the API's host, as it is the site's" do
      assert {:refuse, %{type: "unauthenticated"}} =
               Access.decide([entry()], %{
                 request("POST", "/shop/admin")
                 | host: "API.example.com."
               })

      assert {:refuse, %{type: "unauthenticated"}} =
               Access.decide([entry()], %{
                 request("POST", "/shop/admin")
                 | host: "api.example.com.:443"
               })
    end

    test "an IPv6 host keeps its address" do
      ipv6 =
        Access.entry(%{id: "api-6", name: "v6", base_path: nil, document: document()}, ["[::1]"])

      assert {:refuse, _} =
               Access.decide([ipv6], %{request("GET", "/orders") | host: "[::1]:8443"})
    end

    test "a wildcard host written in capitals still matches" do
      wild =
        Access.entry(
          %{id: "api-3", name: "w", base_path: nil, document: document()},
          ["*.Example.COM"]
        )

      assert {:refuse, _} =
               Access.decide([wild], %{request("GET", "/orders") | host: "a.example.com"})
    end

    test "a requirement with no scopes lets any signed-in client in, deciding nothing more" do
      assert {:refuse, %{type: "unauthenticated", status: 401}} =
               Access.decide([entry()], request("GET", "/shop/profile"))

      # A pass, not a grant: the pipelines' own blocks still apply.
      assert Access.decide([entry()], request("GET", "/shop/profile", client(@admin))) == :pass
    end

    test "an open operation passes but grants nothing" do
      assert Access.decide([entry()], request("GET", "/shop/users/me", client(@admin))) == :pass
    end

    test "a path an upstream could read as another is refused at the API's host" do
      reader = client(@admin, [], ["admin"])

      for path <- [
            "/shop/users/..%2Fadmin",
            "/shop/users/%2e%2e",
            "/shop/users/..",
            "/shop/users/./x",
            "/x/../shop/admin",
            "//shop/users",
            "/shop//users",
            "/shop/users/a%5Cb",
            "/shop/users/%zz",
            "/shop/users/..;",
            "/shop/users/..;x/admin",
            "/shop/users/%2e%2e;jsessionid=1"
          ] do
        assert {:refuse, %{type: "forbidden", status: 403}} =
                 Access.decide([entry()], request("GET", path, reader)),
               path
      end

      # A trailing slash is no such path; at another host nothing is checked.
      assert {:granted, _} = Access.decide([entry()], request("GET", "/shop/users/", reader))

      assert Access.decide([entry()], %{request("GET", "/x/../y") | host: "other.example.com"}) ==
               :pass
    end

    test "the base path's case is ignored, the operation's is not" do
      assert {:refuse, %{type: "unauthenticated"}} =
               Access.decide([entry()], request("GET", "/SHOP/users"))

      assert {:refuse, %{type: "forbidden"}} =
               Access.decide([entry()], request("GET", "/Shop/Users", client(@admin)))
    end

    test "a method the literal path lacks falls to the template that has it" do
      assert {:granted, _} =
               Access.decide(
                 [entry()],
                 request("DELETE", "/shop/users/me", client(@admin, [], ["admin"]))
               )
    end
  end

  describe "normalize_holders/1" do
    test "drops empty scopes and duplicates" do
      assert {:ok, %{"a" => %{"groups" => ["ops"], "clients" => []}}} =
               Access.normalize_holders(%{
                 "a" => %{"groups" => ["ops", " ops"], "clients" => []},
                 "b" => %{"groups" => [], "clients" => []}
               })
    end

    test "refuses bad names in words" do
      assert {:error, "\"Ops\": a group name" <> _} =
               Access.normalize_holders(%{"a" => %{"groups" => ["Ops"]}})

      assert {:error, "\"x y\": a scope" <> _} =
               Access.normalize_holders(%{"x y" => %{"groups" => ["ops"]}})

      assert {:error, "\"nope\": not a client id"} =
               Access.normalize_holders(%{"a" => %{"clients" => ["nope"]}})
    end
  end

  describe "grid/2 and put_requirements/3" do
    test "the grid shows one-scope requirements as ticks and others as written" do
      grid = Access.grid(document(), %{"spare" => %{"groups" => ["x"], "clients" => []}})

      assert grid.scopes == [
               "admin",
               "audit",
               "health:read",
               "spare",
               "users:read",
               "users:write"
             ]

      users = Enum.find(grid.rows, &(&1.key == "GET /users"))
      assert users.ticked == ["admin", "users:read"]
      admin = Enum.find(grid.rows, &(&1.key == "POST /admin"))
      assert admin.ticked == [] and admin.written == ["admin and audit"]
      assert Enum.find(grid.rows, &(&1.key == "GET /users/me")).open?
    end

    test "ticks are written under the document's only scheme, other shapes kept" do
      written =
        Access.put_requirements(document(), %{
          "PUT /users" => ["users:write", "admin"],
          "POST /admin" => [],
          "GET /health" => []
        })

      assert written["paths"]["/users"]["put"]["security"] == [
               %{"oauth" => ["users:write"]},
               %{"oauth" => ["admin"]}
             ]

      assert written["paths"]["/admin"]["post"]["security"] == [%{"oauth" => ["admin", "audit"]}]
      assert written["paths"]["/health"]["get"]["security"] == []
    end

    test "a document with no scheme gets the grid's own, listing the scopes used" do
      document = %{"openapi" => "3.0.3", "paths" => %{"/health" => %{"get" => %{}}}}
      written = Access.put_requirements(document, %{"GET /health" => ["health:read"]})

      assert written["paths"]["/health"]["get"]["security"] == [
               %{"alternera" => ["health:read"]}
             ]

      assert %{"type" => "oauth2", "flows" => %{"clientCredentials" => %{"scopes" => scopes}}} =
               written["components"]["securitySchemes"]["alternera"]

      assert scopes == %{"health:read" => ""}
    end

    test "a requirement with no scopes, or under another scheme, is kept" do
      document = %{
        "openapi" => "3.0.3",
        "paths" => %{
          "/a" => %{
            "get" => %{"security" => [%{"bearer" => []}, %{"oauth" => ["read"]}]}
          }
        },
        "components" => %{
          "securitySchemes" => %{
            "bearer" => %{"type" => "http", "scheme" => "bearer"},
            "oauth" => %{"type" => "oauth2", "flows" => %{}}
          }
        }
      }

      written = Access.put_requirements(document, %{"GET /a" => ["read", "write"]})

      assert written["paths"]["/a"]["get"]["security"] == [
               %{"oauth" => ["read"]},
               %{"alternera" => ["write"]},
               %{"bearer" => []}
             ]
    end

    test "an operation that inherits the document's security keeps its other requirements" do
      document = %{
        "openapi" => "3.0.3",
        "security" => [%{"bearer" => []}, %{"oauth" => ["read"]}],
        "paths" => %{"/a" => %{"get" => %{}}},
        "components" => %{
          "securitySchemes" => %{
            "bearer" => %{"type" => "http", "scheme" => "bearer"},
            "oauth" => %{"type" => "oauth2", "flows" => %{}}
          }
        }
      }

      written = Access.put_requirements(document, %{"GET /a" => ["read", "write"]})

      assert written["paths"]["/a"]["get"]["security"] == [
               %{"oauth" => ["read"]},
               %{"alternera" => ["write"]},
               %{"bearer" => []}
             ]
    end

    test "only the operations named are written" do
      written = Access.put_requirements(document(), %{"GET /health" => ["admin"]})
      assert written["paths"]["/users"] == document()["paths"]["/users"]
    end

    test "an untouched operation with nothing to say stays without security" do
      document = %{"openapi" => "3.0.3", "paths" => %{"/a" => %{"get" => %{}}}}
      assert Access.put_requirements(document, %{"GET /a" => []}) == document
    end

    test "the YAML keeps its comments where only an operation changed" do
      text = """
      openapi: 3.0.3
      # The shop.
      info:
        title: Shop
        version: "1"
      paths:
        /users:
          get:
            # Lists users.
            summary: List
            security:
              - oauth: [users:read]
      components:
        securitySchemes:
          oauth:
            type: http
            scheme: bearer
      """

      {:ok, document, _text} = YamlSource.read(text)

      {written, expected} =
        Access.put_requirements_source(text, document, %{"GET /users" => ["admin"]})

      assert written =~ "# The shop."
      assert written =~ "# Lists users."
      assert {:ok, ^expected, _} = YamlSource.read(written)
      assert expected["paths"]["/users"]["get"]["security"] == [%{"oauth" => ["admin"]}]
    end
  end

  describe "coverage/2 and documented?/2" do
    defp pipeline(host, conditions), do: %{host_pattern: host, conditions: conditions}

    defp path(op, value), do: %{"type" => "path", "pattern" => value, "operator" => op}
    defp get, do: %{"type" => "method", "value" => "GET", "operator" => "equals"}

    test "a pipeline at the API's host and under its base path is covered whole" do
      assert {:all, %{id: "api-1"}} =
               Access.coverage(
                 [entry()],
                 pipeline("api.example.com", [path("equals", "/shop/health"), get()])
               )

      assert {:all, _} =
               Access.coverage(
                 [entry()],
                 pipeline("api.example.com", [path("starts_with", "/shop/users/")])
               )
    end

    test "one that also takes other paths or hosts is covered in part" do
      assert {:some, _} = Access.coverage([entry()], pipeline("api.example.com", []))

      assert {:some, _} =
               Access.coverage(
                 [entry()],
                 pipeline("*.example.com", [path("equals", "/shop/health")])
               )
    end

    test "one elsewhere is not covered" do
      assert Access.coverage([entry()], pipeline("api.example.com", [path("equals", "/other")])) ==
               nil

      assert Access.coverage([entry()], pipeline("other.example.com", [])) == nil
    end

    test "the API decides for a pipeline only where every operation it takes asks for a scope" do
      assert Access.decides?(
               entry(),
               pipeline("api.example.com", [path("equals", "/shop/health"), get()])
             )

      # /users/me is open, /profile any signed-in client: the block still applies.
      refute Access.decides?(
               entry(),
               pipeline("api.example.com", [path("starts_with", "/shop/users/")])
             )

      refute Access.decides?(
               entry(),
               pipeline("api.example.com", [path("equals", "/shop/profile"), get()])
             )

      refute Access.decides?(entry(), pipeline("api.example.com", [path("equals", "/shop/x")]))
    end

    test "a path the document does not list is said" do
      assert Access.documented?(
               entry(),
               pipeline("api.example.com", [path("equals", "/shop/health"), get()])
             )

      assert Access.documented?(
               entry(),
               pipeline("api.example.com", [path("equals", "/shop/users/7"), get()])
             )

      refute Access.documented?(
               entry(),
               pipeline("api.example.com", [path("equals", "/shop/docs/x")])
             )

      assert Access.documented?(
               entry(),
               pipeline("api.example.com", [path("starts_with", "/shop/users")])
             )

      assert Access.documented?(
               entry(),
               pipeline("api.example.com", [path("starts_with", "/shop/users/42/")])
             )

      refute Access.documented?(
               entry(),
               pipeline("api.example.com", [path("starts_with", "/shop/orders/")])
             )

      refute Access.documented?(
               entry(),
               pipeline("api.example.com", [
                 path("equals", "/shop/health"),
                 %{"type" => "method", "value" => "POST", "operator" => "equals"}
               ])
             )
    end
  end
end
