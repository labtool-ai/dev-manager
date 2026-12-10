# devmanager-mcp

MCP bridge for **DevManager** — lets AI tools (Claude Code, Codex, Cursor…) control your local dev processes.

DevManager runs a local control API on `127.0.0.1:39125`; this package exposes it as MCP tools over stdio.

## Use

Keep DevManager running, then register the bridge with your AI tool:

```bash
claude mcp add -s user devmanager -- npx --prefer-offline @labtool/devmanager-mcp@latest
codex  mcp add devmanager -- npx --prefer-offline @labtool/devmanager-mcp@latest
```

## Tools

**Inspect** — `list_projects` (filter by `tag` / `state` / `q`) · `list_tags` · `health` · `get_logs` · `get_merged_logs` · `list_ports`

**One project** — `start_project` · `stop_project` · `restart_project` · `wait_ready` · `clear_logs`

**Many at once** — `start_tag` / `stop_tag` (a whole group) · `start_profile` / `stop_profile` (a saved combination, started in order) · `stop_all`

**Profiles** — `list_profiles` · `create_profile` · `update_profile` · `delete_profile`

**Ports** — `kill_port`

**Projects** — `create_project` · `update_project` · `delete_project`

Anything that takes a project or a profile accepts `name` or `id`, interchangeably.

Two things worth knowing:

- **`start_project` refuses to fight over a port.** If the port is already taken it returns `error: "port_in_use"` plus a `conflict` object naming the occupier — another DevManager project, or an outside process with its pid and command. Retry with `force: true` to stop the occupier first.
- **Starting is asynchronous.** `start_project` returns as soon as the process is spawned. Follow it with `wait_ready`, whose `outcome` distinguishes `ready` (the port actually answers) from `running` (alive, but nothing to probe), `stopped` (it died — read `get_logs`) and `timeout`.

Override the API base with `DEVMANAGER_URL` if needed (default `http://127.0.0.1:39125`).
