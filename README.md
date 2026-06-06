# Megra V1 Contracts

Solidity sources for Megra launchpad + LT (leverage & yield vaults) on BNB Chain.

## Contents

- `contracts/` — production V1 sources (V2/V3 drafts excluded)
- `ADDRESSES.md` — BSC mainnet addresses (core + 50 LT vaults + adapters)
- `deploy-production.json` — machine-readable LT manifest

## Compile (optional)

From a checkout with Node.js:

```bash
npm install solc@0.8.19
node compile.cjs
```

Artifacts land in `out/` (gitignored).

## License

See repository license file.
