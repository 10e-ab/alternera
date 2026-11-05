defmodule AlterneraProxy.Repo.Migrations.SignInMethodsForBothDoors do
  @moduledoc """
  A proxy user's `auth_methods` now cover both doors
  (`Accounts.SignInMethods`): an API key, a trusted issuer's token and an
  access certificate at a reverse site sign in only when the user has the
  method. Users that sign in that way today get it, so nobody loses
  access:

  * `api_key` for every user with an API key;
  * `jwt` for every user with a trusted-issuer subject;
  * `client_cert` for every user with an access certificate that may sign
    in at a reverse site, unless it combines its methods with `all`, where
    adding the certificate would demand one at the forward port as well.

  Data only: the column is `text[]` and the new values are allowed by the
  resource's constraint. `down` removes `api_key` and `jwt`, which an older
  release does not know; a `client_cert` added here stays, since nothing
  tells it from one ticked by hand.
  """

  use Ecto.Migration

  def up do
    execute("""
    UPDATE proxy_users p SET auth_methods = array_append(p.auth_methods, 'api_key')
    WHERE NOT ('api_key' = ANY(p.auth_methods))
      AND EXISTS (SELECT 1 FROM proxy_user_api_keys k WHERE k.proxy_user_id = p.id)
    """)

    execute("""
    UPDATE proxy_users p SET auth_methods = array_append(p.auth_methods, 'jwt')
    WHERE NOT ('jwt' = ANY(p.auth_methods))
      AND EXISTS (SELECT 1 FROM proxy_user_jwt_subjects s WHERE s.proxy_user_id = p.id)
    """)

    execute("""
    UPDATE proxy_users p SET auth_methods = array_append(p.auth_methods, 'client_cert')
    WHERE NOT ('client_cert' = ANY(p.auth_methods))
      AND p.auth_match = 'any'
      AND (p.all_reverse_sites OR cardinality(p.reverse_site_ids) > 0)
      AND EXISTS (SELECT 1 FROM proxy_client_certificates c WHERE c.proxy_user_id = p.id)
    """)
  end

  def down do
    execute("""
    UPDATE proxy_users
    SET auth_methods = array_remove(array_remove(auth_methods, 'api_key'), 'jwt')
    WHERE 'api_key' = ANY(auth_methods) OR 'jwt' = ANY(auth_methods)
    """)
  end
end
