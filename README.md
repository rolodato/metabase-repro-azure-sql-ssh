# Azure SQL + SSH tunnel repro (Bicep)

Deploys the infrastructure to reproduce the Metabase ⇄ Azure SQL ⇄ SSH-tunnel issue:

1. **A regular Azure SQL Database** (serverless) — the "normal" SQL server.
2. **An Azure SQL Managed Instance** (public endpoint on 3342) — where the problem appears.
3. **An SSH tunnel host** — a public container both of the above sit behind.
4. **A second SSH tunnel host inside the MI VNet** (a small VM, `tunnel-vm.bicep`) — for the MI *private* endpoint.

You create the Metabase connections and observe the behaviour yourself; this only builds the infra.

## Deploy

```bash
az group create -n mb-sql-tunnel-repro -l centralus
ssh-keygen -t rsa -b 3072 -m PEM -f mb_tunnel -N ''          # RSA/PEM: Metabase's SSH lib needs it
az deployment group create -g mb-sql-tunnel-repro -f main.bicep \
  -p sshPublicKey="$(cat mb_tunnel.pub)" adminPassword='<16+ chars, 3 of upper/lower/digit/symbol>'
```

The Managed Instance takes ~30 min. Add `--no-wait` and poll `az sql mi show -g mb-sql-tunnel-repro -n <miName> --query state`.

Parameters worth knowing: `miConnectionType` (default `Redirect` = Azure's default, which breaks SSH tunnels; `Proxy` makes them work), `miPublicEndpoint` (default `false`; `true` adds the `.public.` hostname on 3342, always proxy), `location` (new SQL servers/MIs are capacity-closed in some big regions; `centralus` has worked), `useFreeDb` (default true — the $0 SQL DB offer, one per subscription+region; set `false` if already used), `miAllowedSource` (default `Internet`; tighten to your tunnel host's egress + Metabase egress IPs for anything real).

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

**4. Managed Instance *private* endpoint via an in-VNet tunnel — same behaviour as 2/3.**
Most customers don't use the `public` hostname. An MI has two endpoints:

| Hostname | Port | Reachable from | Default connection type |
|---|---|---|---|
| `<mi>.<zone>.database.windows.net` | 1433 | inside the VNet only (or peered / VPN) | Redirect |
| `<mi>.public.<zone>.database.windows.net` | 3342 | the internet, if `publicDataEndpointEnabled` | Proxy |

The public ACI tunnel host can't reach the private one, so `main.bicep` also deploys `mb-tunnel-vm` into a
second subnet of the MI VNet. Tunnel host = `vnet_tunnel_host`, port `22`, user `azureuser`, key `mb_tunnel`;
DB host = `managed_instance_private_host`, port `1433`, db `master`.
With `miConnectionType=Proxy`:
- Username `mbadmin` → `Cannot open server "localhost"` (40532), exactly like scenario 2.
- Username `mbadmin@<managed_instance_shortname>` with the scenario-3 login → **works**.

With `miConnectionType=Redirect` (the default here, and Azure's default) → **nothing works through the tunnel**,
whatever the username. The gateway answers the login with a redirect to the node's private IP, e.g.
`unable to open tcp connection with host '10d0d0d12.tr45880.centralus1-a.worker.database.windows.net:1433': dial tcp 10.0.0.12:1433: i/o timeout`
(sqlcmd) or `The TCP/IP connection to the host localhost, port <n> has failed … unexpected pre-login response` / `Timed out after 10.0 s`
(Metabase). The driver opens that second connection itself, outside the tunnel. The same login from the tunnel VM
*without* a tunnel works, because the VM is inside the VNet.

Two things to check on a customer MI using the private endpoint:
- `az sql mi show --query proxyOverride` must be `Proxy`. In `Redirect` (the VNet-local default since Oct 2025;
  `Default` is now an alias for it) the gateway tells the client to reconnect to the node's private IP on port 1433;
  the JDBC driver does that itself, *outside* the tunnel, and Metabase can't reach a private IP. This repro sets
  `proxyOverride: 'Proxy'`. The public endpoint (:3342) always uses proxy, which is why scenario 2/3 never hit this.
  Docs: https://learn.microsoft.com/azure/azure-sql/managed-instance/connection-types-overview and
  https://learn.microsoft.com/azure/azure-sql/managed-instance/public-endpoint-overview
- Metabase connects to `localhost`, so the server certificate name doesn't match. Set **Use a secure connection (SSL)**
  on and add `trustServerCertificate=true` to *Additional JDBC options*, or the TLS handshake fails before login.

(Bonus — no tunnel at all: point Metabase straight at `managed_instance_host:3342` with plain `mbadmin`. It just works, because the gateway gets the real server name directly. Requires `miAllowedSource` to permit Metabase's egress IPs.)

## Why

The tunnel makes Metabase connect to `localhost`, so Azure's gateway can't tell which server you mean (`Cannot open server`, error 40532 — a *routing* failure, before authentication). `@servername` is the routing hint. SQL Database strips it before auth; Managed Instance keeps it, so the workaround is a login named to match. The real fix belongs in Metabase: send the true server name for routing while dialing the tunnel (a driver-level socket-factory change).

## Teardown

```bash
az group delete -n mb-sql-tunnel-repro --yes --no-wait
```

The Managed Instance (~$0.74/hr), the container (~$0.05/hr) and the tunnel VM (~$0.07/hr) bill while running; the SQL Database is free with `useFreeDb`. Billing stops as soon as the delete is triggered.
