@echo off
setlocal enabledelayedexpansion
rem Publish the five @eswap/* packages in dependency order.
rem Run after `npm login` (or with NODE_AUTH_TOKEN set).

set "ROOT=%~dp0.."
cd /d "%ROOT%"

set "FAILED="
for %%P in (
  agent-integrations\core
  agent-integrations\mcp-server
  agent-integrations\game-plugin
  agent-integrations\agentkit-eswap
  agent-integrations\plugin-eswap
) do (
  set "CURRENT=%%P"
  echo ==^> Publishing %%P
  pushd "%%P" || goto fail
  call npm run build || goto fail
  call npm publish --access public || goto fail
  popd
)

echo SUCCESS: all 5 @eswap/* packages published
exit /b 0

:fail
if defined CURRENT (echo ERROR: failed to publish !CURRENT! 1>&2) else (echo ERROR: publish failed 1>&2)
exit /b 1
