defmodule AlterneraWeb.DocumentControllerTest do
  @moduledoc """
  The media type a document is stored with is its uploader's word, or a
  mail's: the download is served under it only when it can be neither a
  script, a stylesheet nor a page of the app's own origin.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Landscape.Systems

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, role: :tenant_admin})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin, erp: erp}
  end

  defp download(ctx, media_type) do
    {:ok, document} =
      Threads.upload(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        name: "file.bin",
        media_type: media_type,
        data: "alert(1)"
      })

    get(ctx.conn, "/documents/#{document.id}/download?tenant_id=#{ctx.tenant.id}")
  end

  for type <- ~w(text/javascript application/javascript text/css text/html image/svg+xml) do
    test "#{type} is served as bytes", ctx do
      conn = download(ctx, unquote(type))
      assert response(conn, 200) == "alert(1)"
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end
  end

  for type <- ~w(application/pdf image/png text/plain application/problem+json) do
    test "#{type} keeps its type", ctx do
      conn = download(ctx, unquote(type))
      assert [unquote(type) <> _] = get_resp_header(conn, "content-type")
    end
  end
end
