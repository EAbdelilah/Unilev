# GitHub Actions npm publish setup

The tag-triggered workflow is in
`.github/workflows/publish-npm.yml`. It builds and publishes the five
`@eswap/*` packages in dependency order when a `v*` tag is pushed.

## 1. Add the npm token secret

1. Go to the GitHub repository **Settings → Secrets and variables → Actions → New repository secret**.
2. Name the secret `NPM_TOKEN`.
3. Create the token at https://www.npmjs.com/settings/tokens:
   - **Access Tokens → Generate New Token → Automation**
   - Scope it to publish rights for the `@eswap` scope.
4. Paste the token value as the secret value and save it.

The workflow exposes it to each publish step as `NODE_AUTH_TOKEN`; it is never
printed in logs.

## 2. Trigger a publish

```bash
git tag v1.0.0
git push origin v1.0.0
```

The `v*` tag starts the `Publish npm packages` job. Watch it under the
repository **Actions** tab.

## Notes

- `agent-integrations/core` is published first; the other four packages depend
  on `@eswap/core`.
- To re-publish a patched version, bump the version in the affected
  `package.json` files and push a new tag (for example `v1.0.1`).
- No npm credentials are stored in this repository.
