# Agent-Native Distribution - Submission Pack

State of the artifacts and exactly what remains. **Nothing in this file can be
executed autonomously**: every registry needs an account, an npm publish token or
a GitHub PR authored from the project's own account. The package artifacts are
ready; the submissions are not done.

## Packages to publish (npm, MIT)

| Package | Path | Registry identity |
|---|---|---|
| `@eswap/core` | `agent-integrations/core` | npm |
| `@eswap/mcp-server` | `agent-integrations/mcp-server` | npm + MCP registry (`io.github.EAbdelilah/eswap-mcp-server`) |
| `@eswap/agentkit-action-provider` | `agent-integrations/agentkit-eswap` | npm |
| `@eswap/game-plugin` | `agent-integrations/game-plugin` | npm |

Build/test each package first (`npm install && npm run build && npm test` in the
package directory). The MCP package ships `server.json` and `smithery.yaml`; its
`package.json` now carries `mcpName` matching `server.json` (required by the
official registry).

## Registry submissions

### 1. Official MCP Registry (registry.modelcontextprotocol.io)
- [ ] Publish `@eswap/mcp-server` to npm.
- [ ] Install `mcp-publisher`, authenticate with the GitHub account that owns
      `EAbdelilah` (the namespace is `io.github.EAbdelilah`).
- [ ] From `agent-integrations/mcp-server`: `mcp-publisher publish` (reads
      `server.json`). Check the current CLI docs before running - the flow has
      changed during 2025-2026.
- Blocked on: npm token + GitHub account access.

### 2. Smithery (smithery.ai)
- [ ] `smithery.yaml` is ready (stdio, `BASE_RPC_URL` config).
- [ ] Submit the repository/package through the Smithery dashboard or CLI.
- Blocked on: Smithery account.

### 3. Glama (glama.ai)
- [ ] Glama indexes public GitHub MCP servers automatically; claim the listing
      and add the README/tool descriptions through the dashboard.
- Blocked on: GitHub repo public + Glama account.

### 4. Awesome MCP Servers (github.com/punkpeye/awesome-mcp-servers)
- [ ] Open a PR adding one line under the appropriate category:
      `- [@eswap/mcp-server](https://github.com/EAbdelilah/eswap-public-integrations/tree/main/agent-integrations/mcp-server) - 0% interest 5x spot margin on Base with quotes, position opening and pool telemetry.`
- Blocked on: GitHub PR from the project account.

### 5. Coinbase AgentKit (github.com/coinbase/agentkit)
- [ ] Publish `@eswap/agentkit-action-provider`.
- [ ] PR adding the provider under `typescript/action-providers/eswap` (package,
      README entry, tests). Follow the repo's contributing guide.
- Blocked on: npm publish + GitHub PR.

## Definition of done
- All four packages published on npm.
- MCP server listed in the official registry, Smithery and Glama; AgentKit PR
  merged.
- README on each registry points at the public repo and the MIT license.

## Environment limitation (this machine)
`node_modules` is absent at the repo root, so the agent packages cannot be
built or tested here; only the manifests were finalized. Run the builds where
the dependencies are installed before publishing.
