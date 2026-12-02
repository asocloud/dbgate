# ASO Data tools

DbGate is a separate Compose project for CSV imports, queries, and cleaning at `https://dbgate.aso.africa`. Open the HTTPS link and sign in through Authelia with an individual team account and TOTP. Nginx signs in to DbGate on behalf of authorized users. The shared database role has read access to reporting data across all tenants and owns `staging`. Team members share the DbGate workspace, including its imports.

## Review and preflight

Before changing production, record a recent recoverable Datastore backup and a successful restore drill on a separate instance. Use the [Datastore backup and restore runbook](https://github.com/asocloud/datastore/blob/main/ops/README.md#backup-and-restore). Confirm the deployed PostgreSQL version (`SHOW server_version` with an existing restricted login), its Docker network and subnet, the CA and certificate hostname, and that PostgreSQL has no public port mapping. Check that `3600` and `9091` are available. Review the host firewall, Docker routing, and SSH forwarding policy so remote clients can reach the services only through HTTPS and Nginx authorization.

Review [the role provisioning SQL](provision.sql), [the SQL permission checks](verify.sql), [Compose](compose.yaml), [Nginx](nginx.conf.example), [Authelia](authelia.yaml), and any live SQL or server configuration changes before applying them. Provision on a separate instance first. Use a non-superuser DBA with `CREATEROLE`, database ownership or equivalent grant permissions, and ownership of the reporting tables. The script prompts for the role password and rolls back if the role, schema, or policies already exist, or if effective privileges exceed the intended scope.

PostgreSQL grants `TEMPORARY` to `PUBLIC` by default. If the role would inherit `TEMPORARY` or `CREATE`, review the database and schema ACLs and preserve explicitly needed privileges for existing roles before removing the relevant `PUBLIC` grants. PostgreSQL has no per-role deny for a `PUBLIC` grant. Check the effective permissions for existing users after any change. Review the database's authentication rules to restrict `dbgate_user` to TLS connections to `aso_datastore` from the private Docker subnet. If a broader rule would match, submit an exact diff for review. Place the role's narrow `hostssl` rule and role-specific rejects ahead of any broader rules so other databases and interfaces remain inaccessible to this login.

## Install and verify

1. Clone this repository into `/opt/apps/dbgate` on the deployment host. Set `umask 077` and copy `.env.example` to `.env` and `users_database.yml.example` to `users_database.yml`. Set the network name, PostgreSQL certificate hostname and CA, and distinct upstream DbGate and database passwords. Generate both Authelia secrets independently. Keep both local files at mode `0600` and out of version control. Run `docker compose config --quiet` to validate without printing credentials.
2. From an administrative terminal with verified TLS settings (`PGHOST`, `PGPORT`, `PGSSLMODE=verify-full`, and `PGSSLROOTCERT`), run `psql -X -U <dba-role> -d aso_datastore -f provision.sql`. Open a fresh connection with `psql -X -U dbgate_user -d aso_datastore -f verify.sql` from the allowed network. The check confirms staging writes, read privileges on reporting tables, restricted ACLs, and failures for public table creation and writes. On the test instance, confirm that known reporting rows from more than one tenant are visible without setting a tenant context.
3. Create one Authelia entry per approved admin in `users_database.yml`. Generate password hashes using `docker compose run --rm --no-deps authelia authelia crypto hash generate argon2` in a private terminal. [Authelia passwords](https://www.authelia.com/reference/guides/passwords/)
4. Point public DNS for `dbgate.aso.africa` at the deployment host. Provision a browser-trusted certificate for the hostname and install the site on the machine's Nginx. If the certificate paths differ, update `nginx.conf.example` in the deployment directory and review that copy before installing it. From `/opt/apps/dbgate`, run:

   ```sh
   sudo install -m 0644 nginx.conf.example /etc/nginx/conf.d/aso-dbgate.conf
   sudo ./deploy.sh
   ```

   The script generates a root-only Nginx snippet at `/etc/nginx/snippets/aso-dbgate-upstream-auth.conf` from `LOGIN` and `PASSWORD` in `.env`. Nginx sends those credentials to DbGate after Authelia authorizes the request. Keep the snippet private. The script starts both services, checks that direct DbGate requests require credentials, and reloads Nginx. Its final HTTPS probe verifies the redirect to Authelia for a signed-out request. Nginx authorizes API requests and WebSocket upgrades as well as pages. If Nginx moves into Docker, remove both Compose `ports` sections, attach Nginx and these upstream services to a private proxy network, and send traffic to `dbgate:3000` and `authelia:9091`. Keep PostgreSQL on its existing private network. [Nginx authorization](https://nginx.org/en/docs/http/ngx_http_auth_request_module.html) · [DbGate web settings](https://docs.dbgate.io/dbgate/customization/env-variables/#web--permission-configuration)
5. Enroll an admin's TOTP with `docker compose exec authelia authelia storage user totp generate <username> --config /config/configuration.yml`. The command prints a sensitive enrollment secret. Hand it to the verified admin in person or through an approved private credential channel and clear any temporary copies. Password reset is DBA-managed and Authelia has no email integration in this setup. To offboard an admin, remove their Authelia entry and run `docker compose up -d --force-recreate authelia` to reload the file and clear proxy sessions. [TOTP enrollment command](https://www.authelia.com/reference/cli/authelia/authelia_storage_user_totp_generate/)
6. From a public network, verify that a signed-out visitor is redirected to Authelia and that a password-only session and a non-admin session are denied access to DbGate. Verify that an admin reaches DbGate after signing in with their Authelia password and TOTP. Connect to **ASO Datastore** and open **Export database** from the **Create new** menu. Set the source to **CSV files(s)**, upload a synthetic CSV, set the target to **Current DB** and schema to **staging**, and select **Run**. Query and edit the sample, then remove its table. Nginx accepts upload requests up to 64 MiB. [DbGate import documentation](https://docs.dbgate.io/dbgate/working-with-data/export-import/)
7. Check that the API and WebSocket work for the signed-in admin and reject cross-origin writes and upgrades. From a public network, test that ports `3600`, `9091`, and `5432` are unreachable from other machines over IPv4 and, where available, IPv6.
8. To show **Data tools**, set `DATA_TOOLS_URL=https://dbgate.aso.africa` in the dashboard deployment `.env` and use the normal dashboard release workflow. Verify the link appears for authenticated dashboard admins, unauthenticated requests to `/api/v1/admin/session` return `401`, dashboard cookies have no `Domain` attribute, and writes require the dashboard origin and a valid CSRF token. Clear the setting and redeploy to remove the link.

## Start, stop, update, and rollback

Run these commands from the standalone project directory. Start with `sudo ./deploy.sh` after completing first-time setup. Stop with `docker compose stop`. Use `sudo` for Docker commands if your account requires it. Run `./check-deploy.sh` locally to verify the release order and failure checks with fixture commands.

Before a DbGate update, stop DbGate and save the current Compose file and its state. The archive can contain private workspace data. Keep it alongside the protected deployment files. For an Authelia update, back up its state volume, user file, and encryption key, and retain the previous image and configuration.

```sh
umask 077
docker compose stop dbgate
cp compose.yaml compose.previous.yaml
docker compose run --rm --no-deps -T --entrypoint tar dbgate -C /root/.dbgate -cf - . > dbgate-state.tar
tar -tf dbgate-state.tar >/dev/null
```

Update the DbGate image pin in `compose.yaml`, then run `sudo ./deploy.sh`. Keep the previous image locally and rerun the login, import, and network checks. For an existing deployment adopting the single-login setup, review and install the updated Nginx site as in step 4, then run the deploy script. The existing credentials can stay in place.

To roll back, stop DbGate, run `cp compose.previous.yaml compose.yaml`, and run `docker compose up -d --pull never`. When rolling back the single-login setup, reinstall the matching previous Nginx site and run `sudo nginx -t && sudo systemctl reload nginx`. If the updated image changed the volume format, restore from the verified archive before restarting. With DbGate stopped and the original Compose pin restored, `docker compose down` removes the container. Remove only the incompatible DbGate volume with `docker volume rm aso-dbgate_dbgate-data`, then restore and start.

```sh
docker compose run --rm --no-deps -T --entrypoint tar dbgate -C /root/.dbgate -xf - < dbgate-state.tar
docker compose up -d --pull never
```

These commands preserve PostgreSQL and the `staging` schema. For a database access rollback, stop DbGate and have the DBA review disabling `dbgate_user` login, terminating its active connections, and removing its reporting grants and policies. Preserve staging ownership and tables for recovery.
# dbgate
# dbgate
