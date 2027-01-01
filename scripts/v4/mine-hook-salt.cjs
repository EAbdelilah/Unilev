const fs = require('fs');
const path = require('path');
const { ethers } = require(path.join(process.cwd(), 'dashboard/node_modules/ethers'));

const CREATE2_DEPLOYER = '0x4e59b44847b379578588920cA78FbF26c0B4956C';
const MARGIN_LIB_SALT = ethers.keccak256(ethers.toUtf8Bytes('eswap.v5.marginlib'));
const HIGH_FLAGS = (1n << 158n) | (1n << 153n) | (1n << 152n) | (1n << 148n);
const LOW_MASK = (1n << 14n) - 1n;
const LOW_FLAGS = (1n << 12n) | (1n << 7n) | (1n << 6n) | (1n << 3n);

const [poolManager, priceFeed, logic1, logic2, initialOwner, marginLibOverride] = process.argv.slice(2);
if (!initialOwner) {
  console.error('Usage: node scripts/v4/mine-hook-salt.cjs <poolManager> <priceFeed> <logic1> <logic2> <initialOwner> [marginLibAddr]');
  process.exit(1);
}

const outDir = fs.existsSync('out-deploy/EswapMarginHook.sol/EswapMarginHook.json') ? 'out-deploy' : 'out';
const hookArt = JSON.parse(fs.readFileSync(`${outDir}/EswapMarginHook.sol/EswapMarginHook.json`, 'utf8'));

let libAddr = marginLibOverride;
if (!libAddr) {
  const libArt = JSON.parse(fs.readFileSync(`${outDir}/EswapMarginLib.sol/EswapMarginLib.json`, 'utf8'));
  const libHash = ethers.keccak256(libArt.bytecode.object);
  const packedLib = ethers.concat(['0xff', CREATE2_DEPLOYER, MARGIN_LIB_SALT, libHash]);
  libAddr = '0x' + ethers.keccak256(packedLib).slice(26);
}

let creation = hookArt.bytecode.object;
creation = creation.replace(/__\$[0-9a-fA-F]{34}\$__/g, libAddr.toLowerCase().replace(/^0x/, ''));

const abi = ethers.AbiCoder.defaultAbiCoder();
const args = abi.encode(
  ['address', 'address', 'address', 'address', 'address'],
  [poolManager, priceFeed, logic1, logic2, initialOwner]
);
const initCode = creation + args.slice(2);
const initHash = ethers.keccak256(initCode);

for (let i = 1n; i < 10000000n; i++) {
  const salt = ethers.toBeHex(i, 32);
  const packed = ethers.concat(['0xff', CREATE2_DEPLOYER, salt, initHash]);
  const addrHex = '0x' + ethers.keccak256(packed).slice(26);
  const a = BigInt(addrHex);
  if ((a & HIGH_FLAGS) === HIGH_FLAGS && (a & LOW_MASK) === LOW_FLAGS) {
    console.log(JSON.stringify({
      artifactDir: outDir,
      marginLib: ethers.getAddress(libAddr),
      salt,
      address: ethers.getAddress(addrHex),
      iterations: i.toString()
    }));
    process.exit(0);
  }
}
console.error('HookMiner: salt not found in 10,000,000 iterations');
process.exit(1);
