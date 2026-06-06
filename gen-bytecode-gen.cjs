/**
 * Regenerate MegraBytecodeGen.sol from MEGRA_BYTECODE_GEN seed (changes tagged core bytecode).
 *
 *   node contracts/megra/gen-bytecode-gen.cjs          # sync from .bytecode-gen / env
 *   node contracts/megra/gen-bytecode-gen.cjs --bump     # increment seed → new GENERATION
 */
const fs = require('fs');
const path = require('path');
const { keccak256, solidityPacked } = require('ethers');

const ROOT = path.resolve(__dirname);
const OUT = path.join(ROOT, 'MegraBytecodeGen.sol');
const COUNTER = path.join(ROOT, '.bytecode-gen');

function readSeedFromEnv() {
  const raw =
    process.env.MEGRA_BYTECODE_GEN?.trim() ||
    process.env.CTRLF_BYTECODE_GEN?.trim() ||
    '';
  return raw && /^\d+$/.test(raw) ? raw : '';
}

function readCounterFile() {
  if (!fs.existsSync(COUNTER)) return '';
  const n = parseInt(fs.readFileSync(COUNTER, 'utf8').trim(), 10);
  return Number.isFinite(n) && n > 0 ? String(n) : '';
}

function writeCounter(seed) {
  fs.writeFileSync(COUNTER, String(seed));
}

function generationFromSeed(seed) {
  return keccak256(
    solidityPacked(['string', 'uint256'], ['MegraBytecodeGen/v1', BigInt(seed)]),
  );
}

function renderSol(generation) {
  return `// SPDX-License-Identifier: MIT
// AUTO-GENERATED — do not edit. Run: npm run megra:bump-bytecode
pragma solidity ^0.8.19;

library MegraBytecodeGen {
    bytes32 internal constant GENERATION =
        ${generation};
}
`;
}

function main() {
  const bump = process.argv.includes('--bump');
  let seed = readSeedFromEnv() || readCounterFile() || '1';

  if (bump) {
    seed = String(parseInt(seed, 10) + 1);
  }

  writeCounter(seed);
  const generation = generationFromSeed(seed);
  fs.writeFileSync(OUT, renderSol(generation));

  console.log(`  MegraBytecodeGen seed=${seed}`);
  console.log(`  GENERATION=${generation}`);
  if (bump) {
    console.log('  (bumped — core contracts using MegraBytecodeTagged will have new bytecode)');
  }
}

main();
