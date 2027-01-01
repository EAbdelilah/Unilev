#!/usr/bin/env node
/**
 * CI/build guard for EIP-170 (24,576 B runtime code) and EIP-3860 (49,152 B
 * initcode) on every V5 deployable artifact, for both the default and deploy
 * Foundry profiles.
 *
 * Enforces:
 *  1. Every artifact in the V5 deploy manifest exists in `out/` AND `out-deploy/`.
 *  2. Runtime and initcode sizes are within EIP-170 / EIP-3860 limits.
 *  3. Default and deploy profiles produce identical V5 runtime bytecode sizes,
 *     so an unprofiled `forge build` / `forge script` cannot ship oversized code.
 *  4. `[profile.default].optimizer_runs` == `[profile.deploy].optimizer_runs`,
 *     catching profile drift before a stale artifact can mask it.
 *
 * Run: node scripts/check-eip170.cjs [--profile out|out-deploy]
 *   Without --profile, checks both profiles and cross-profile size parity.
 *   With --profile, checks only that profile's artifacts (plus foundry.toml parity).
 */
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.resolve(__dirname, '..');
const MAX_RUNTIME = 24576;
const MAX_INITCODE = 49152;

// [artifact dir, contract name] — mirrors the V5 release freeze manifest.
const MANIFEST = [
  ['EswapMarginHook.sol', 'EswapMarginHook'],
  ['EswapMarginHookLogic.sol', 'EswapMarginHookLogic'],
  ['EswapMarginHookLogic2.sol', 'EswapMarginHookLogic2'],
  ['EswapRouter.sol', 'EswapRouter'],
  ['EswapRouterExt.sol', 'EswapRouterExt'],
  ['EswapRouterExt.sol', 'EswapRouterExtLib'],
  ['EswapMarginLib.sol', 'EswapMarginLib'],
  ['EswapLeverageQuoter.sol', 'EswapLeverageQuoter'],
  ['PriceFeed.sol', 'PriceFeed'],
];

const PROFILES = ['out', 'out-deploy'];

function hexByteLength(object) {
  if (typeof object !== 'string' || !object.startsWith('0x')) {
    throw new Error('missing bytecode object');
  }
  // Unlinked artifacts contain `__$<34 hex>$__` (40-char) library placeholders.
  // Replace each with 20 zero bytes so the size check is an exact upper bound.
  const linked = object.replace(/__\$[0-9a-fA-F]{34}\$__/g, '0'.repeat(40));
  if (!/^0x[0-9a-fA-F]*$/.test(linked)) {
    throw new Error('unrecognised bytecode placeholder');
  }
  return (linked.length - 2) / 2;
}

function checkFoundryToml() {
  const toml = fs.readFileSync(path.join(ROOT, 'foundry.toml'), 'utf8');
  const runs = {};
  let current = null;
  for (const line of toml.split(/\r?\n/)) {
    const header = line.match(/^\[profile\.([^\]]+)\]/);
    if (header) {
      current = header[1];
      continue;
    }
    if (current === 'default' || current === 'deploy') {
      const m = line.match(/^optimizer_runs\s*=\s*(\d+)/);
      if (m) runs[current] = Number(m[1]);
    }
  }
  const errors = [];
  if (runs.default === undefined || runs.deploy === undefined) {
    errors.push('foundry.toml: could not read optimizer_runs for default and deploy profiles');
  } else if (runs.default !== runs.deploy) {
    errors.push(
      `foundry.toml: [profile.default].optimizer_runs=${runs.default} != [profile.deploy].optimizer_runs=${runs.deploy} ` +
        '(an unprofiled build can emit different, potentially non-deployable bytecode)'
    );
  }
  return { runs, errors };
}

function main() {
  const errors = [];
  const { runs, errors: tomlErrors } = checkFoundryToml();
  errors.push(...tomlErrors);

  const profileArgIndex = process.argv.indexOf('--profile');
  const requestedProfile = profileArgIndex >= 0 ? process.argv[profileArgIndex + 1] : null;
  if (requestedProfile !== null && !PROFILES.includes(requestedProfile)) {
    console.error(`Unknown --profile "${requestedProfile}" (expected one of: ${PROFILES.join(', ')})`);
    process.exit(1);
  }
  const activeProfiles = requestedProfile ? [requestedProfile] : PROFILES;

  const sizes = {};
  for (const profile of activeProfiles) {
    for (const [file, name] of MANIFEST) {
      const artifactPath = path.join(ROOT, profile, file, `${name}.json`);
      const key = `${profile}:${name}`;
      if (!fs.existsSync(artifactPath)) {
        errors.push(`missing artifact ${path.relative(ROOT, artifactPath)} (run make build / make build-deploy)`);
        continue;
      }
      let artifact;
      try {
        artifact = JSON.parse(fs.readFileSync(artifactPath, 'utf8'));
      } catch (e) {
        errors.push(`invalid JSON in ${path.relative(ROOT, artifactPath)}: ${e.message}`);
        continue;
      }
      try {
        const runtime = hexByteLength(artifact.deployedBytecode && artifact.deployedBytecode.object);
        const init = hexByteLength(artifact.bytecode && artifact.bytecode.object);
        sizes[key] = { runtime, init };
        console.log(
          `${profile.padEnd(10)} ${name.padEnd(24)} runtime ${String(runtime).padStart(5)} B` +
            `  init ${String(init).padStart(5)} B`
        );
        if (runtime > MAX_RUNTIME) {
          errors.push(`${key}: runtime ${runtime} B exceeds EIP-170 (${MAX_RUNTIME} B)`);
        }
        if (init > MAX_INITCODE) {
          errors.push(`${key}: initcode ${init} B exceeds EIP-3860 (${MAX_INITCODE} B)`);
        }
      } catch (e) {
        errors.push(`${path.relative(ROOT, artifactPath)}: ${e.message}`);
      }
    }
  }

  if (activeProfiles.length === PROFILES.length) {
    for (const [, name] of MANIFEST) {
      const a = sizes[`out:${name}`];
      const b = sizes[`out-deploy:${name}`];
      if (a && b && a.runtime !== b.runtime) {
        errors.push(
          `profile drift for ${name}: default runtime ${a.runtime} B != deploy runtime ${b.runtime} B ` +
            '(default profile must produce deployable bytecode)'
        );
      }
    }
  }

  console.log(
    `\noptimizer_runs: default=${runs.default ?? '?'} deploy=${runs.deploy ?? '?'} | ` +
      `limits: EIP-170 ${MAX_RUNTIME} B, EIP-3860 ${MAX_INITCODE} B`
  );
  if (errors.length) {
    console.error('\nEIP-170 GUARD FAILED:');
    for (const err of errors) console.error(`  - ${err}`);
    process.exit(1);
  }
  console.log(`EIP-170 GUARD PASSED (${activeProfiles.join(', ')})`);
}

main();
