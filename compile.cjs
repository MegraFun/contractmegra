/**
 * Compile Megra Venus Vault contracts using solc (same as launchpad).
 * Usage: node contracts/ctrl-f-venus-vault/compile.cjs
 */
const fs = require("fs");
const path = require("path");
const solc = require("solc");

const BASE = path.resolve(__dirname);
const OUT = path.join(BASE, "out");

if (!fs.existsSync(OUT)) fs.mkdirSync(OUT, { recursive: true });

require('./gen-bytecode-gen.cjs');

function readSol(rel) {
  return fs.readFileSync(path.join(BASE, rel), "utf8");
}

// Auto-discover all .sol files
const glob = require("path");
function collectSol(dir, prefix) {
  const entries = {};
  for (const f of fs.readdirSync(dir)) {
    const full = path.join(dir, f);
    const key = prefix ? `${prefix}/${f}` : f;
    if (fs.statSync(full).isDirectory()) {
      if (f === "verify" || f === "out") continue;
      Object.assign(entries, collectSol(full, key));
    } else if (f.endsWith(".sol")) {
      const skip = [
        "MegraDexFactoryV2.sol",
        "MegraLaunchpadManagerV2.sol",
        "MegraTradingRouterV2.sol",
        "MegraTradingRouterV3.sol",
        "interfaces/IMegraDexFactoryV2.sol",
      ];
      if (skip.includes(key)) continue;
      entries[key] = { content: fs.readFileSync(full, "utf8") };
    }
  }
  return entries;
}

const sources = collectSol(BASE, "");
const input = {
  language: "Solidity",
  sources,
  settings: {
    optimizer: { enabled: true, runs: 1 },
    viaIR: true,
    evmVersion: "paris",
    outputSelection: {
      "*": {
        "*": ["abi", "evm.bytecode.object", "evm.deployedBytecode.object"],
      },
    },
  },
};

const nSources = Object.keys(sources).length;
console.log(`\n  solc compiling ${nSources} files (viaIR) — ~2-3 phút, không treo…`);
const t0 = Date.now();
const raw = solc.compile(JSON.stringify(input));
console.log(`  solc xong (${((Date.now() - t0) / 1000).toFixed(1)}s)`);
const output = JSON.parse(raw);

if (output.errors) {
  const serious = output.errors.filter((e) => e.severity === "error");
  if (serious.length > 0) {
    console.error("Compilation errors:");
    serious.forEach((e) => console.error(e.formattedMessage || e.message));
    process.exit(1);
  }
  output.errors
    .filter((e) => e.severity === "warning")
    .forEach((w) => console.warn("Warning:", w.formattedMessage || w.message));
}

const contracts = output.contracts || {};
let count = 0;
for (const [file, fileContracts] of Object.entries(contracts)) {
  for (const [name, data] of Object.entries(fileContracts)) {
    const artifact = {
      contractName: name,
      abi: data.abi,
      bytecode: "0x" + (data.evm?.bytecode?.object || ""),
      deployedBytecode: "0x" + (data.evm?.deployedBytecode?.object || ""),
    };
    const outFile = path.join(OUT, `${name}.json`);
    fs.writeFileSync(outFile, JSON.stringify(artifact, null, 2));
    console.log(`  ✓ ${name} → ${path.relative(BASE, outFile)} (${(artifact.bytecode.length / 2).toLocaleString()} bytes)`);
    count++;
  }
}

console.log(`\n  ${count} contracts compiled successfully.`);
