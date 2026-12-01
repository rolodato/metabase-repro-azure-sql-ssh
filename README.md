# Azure SQL + SSH tunnel repro (Bicep)

Deploys the infrastructure to reproduce the Metabase ⇄ Azure SQL ⇄ SSH-tunnel issue:

1. **A regular Azure SQL Database** (serverless) — the "normal" SQL server.
2. **An Azure SQL Managed Instance** (public endpoint on 3342) — where the problem appears.
3. **An SSH tunnel host** — a public container both of the above sit behind.

You create the Metabase connections and observe the behaviour yourself; this only builds the infra.

## Deploy

```bash
az group create -n mb-sql-tunnel-repro -l centralus
ssh-keygen -t rsa -b 3072 -m PEM -f mb_tunnel -N ''          # RSA/PEM: Metabase's SSH lib needs it
az deployment group create -g mb-sql-tunnel-repro -f main.bicep \
  -p sshPublicKey="$(cat mb_tunnel.pub)" adminPassword='<16+ chars, 3 of upper/lower/digit/symbol>'
```

The Managed Instance takes ~30 min. Add `--no-wait` and poll `az sql mi show -g mb-sql-tunnel-repro -n <miName> --query state`.

Parameters worth knowing: `location` (new SQL servers/MIs are capacity-closed in some big regions; `centralus` has worked), `useFreeDb` (default true — the $0 SQL DB offer, one per subscription+region; set `false` if already used), `miAllowedSource` (default `Internet`; tighten to your tunnel host's egress + Metabase egress IPs for anything real).

When it finishes, read the connection values:

```bash
az deployment group show -g mb-sql-tunnel-repro -n main --query properties.outputs -o json
```

`mb_tunnel` (the private key) is what you paste into Metabase's **SSH private key** field; the SSH user is `root`.

## Reproduce the issue in Metabase

Add a **SQL Server** database, **SSH tunnel on**, tunnel host = `ssh_tunnel_host`, port `2222`, user `root`, key `mb_tunnel`.

**1. Regular SQL Database via the tunnel — works with `user@server`.**
Host `regular_sql_host`, port `1433`, db `repro`.
- Username `mbadmin` → fails: `Cannot open server "localhost"`. The tunnel hides the real server name from Azure's gateway.
- Username `mbadmin@<regular_sql_server_shortname>` → **works**. The gateway reads the `@server` to route, then strips it and authenticates `mbadmin`. No special login needed. This is the normal, documented Azure SQL Database behaviour.

**2. Managed Instance via the tunnel — the problem.**
Host `managed_instance_host`, port `3342`, db `master`.
- Username `mbadmin` → fails: `Cannot open server …` (routing: no `@server` hint).
- Username `mbadmin@<managed_instance_shortname>` → fails: `Login failed for user 'mbadmin@…'`. The MI routes on the `@server` but — unlike SQL Database — does **not** strip it, so it tries to authenticate a login literally named `mbadmin@<instance>`, which doesn't exist.

**3. Managed Instance via the tunnel — the workaround.**
Create a login whose name *is* that literal string, then reuse the scenario-2 connection.
Connect to the MI directly (public endpoint `:3342`, username `mbadmin`, the admin password — direct works because there's no tunnel) with sqlcmd / Azure Data Studio, and run:

```sql
CREATE LOGIN [mbadmin@<managed_instance_shortname>] WITH PASSWORD = '<the admin password>';
GO
CREATE USER  [mbadmin@<managed_instance_shortname>] FOR LOGIN [mbadmin@<managed_instance_shortname>];
ALTER ROLE db_datareader ADD MEMBER [mbadmin@<managed_instance_shortname>];
```

Now username `mbadmin@<managed_instance_shortname>` through the tunnel → **works**: the `@server` routes, and a login by that exact name now authenticates.

(Bonus — no tunnel at all: point Metabase straight at `managed_instance_host:3342` with plain `mbadmin`. It just works, because the gateway gets the real server name directly. Requires `miAllowedSource` to permit Metabase's egress IPs.)

## Why

The tunnel makes Metabase connect to `localhost`, so Azure's gateway can't tell which server you mean (`Cannot open server`, error 40532 — a *routing* failure, before authentication). `@servername` is the routing hint. SQL Database strips it before auth; Managed Instance keeps it, so the workaround is a login named to match. The real fix belongs in Metabase: send the true server name for routing while dialing the tunnel (a driver-level socket-factory change).

## Teardown

```bash
az group delete -n mb-sql-tunnel-repro --yes --no-wait
```

The Managed Instance (~$0.74/hr) and the container (~$0.05/hr) bill while running; the SQL Database is free with `useFreeDb`. Billing stops as soon as the delete is triggered.
