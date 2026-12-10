# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

A Uniswap v4 hook that rents a tick range to one address exclusively, so no other address can add liquidity there while the lease runs. The rent, paid in the pool's currency1, is donated to its liquidity providers. Solidity, Foundry, Apache-2.0, unaudited.

- Source: https://github.com/nirholas/range-rent
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/RangeRentHook.sol`: the hook (`configure`, `lease`, `settleRent`, `rangeOf`, `heldBy`, `rentFor`, `leaseOf`, `pendingRent`, and the v4 callbacks `afterInitialize` and `beforeAddLiquidity`).
- `src/base/PoolConfigurable.sol`: permissionless per-pool configuration before the pool exists. `src/base/ForgeMetadata.sol`, `src/interfaces/IHookMetadata.sol`: the on-chain `hookName()`, `specURI()` and friends.
- `src/libraries/Chains.sol`: `PoolManager` address per chain id.
- `src/demo/`: a router and tokens for the local demo only.
- `test/RangeRentHook.t.sol`: Foundry tests; `test/utils/ForgeTest.sol` is the shared harness.
- `script/Deploy.s.sol` (mines a CREATE2 salt for the 0x1800 flag bits; the constructor takes only the `PoolManager`), `script/DeployLocal.s.sol` (anvil demo).
- `hook.json`: manifest the contract's `specURI()` points at. `docs/`: deploying and integrating notes.
- `web/`: static site source (`node web/build.mjs` writes `web/dist`, which is gitignored). `lib/`: git submodules.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/range-rent
```

There is no npm install step: `package.json` only wraps the site build and `forge`.

## Commands

| Task | Command |
|---|---|
| build contracts | `forge build` |
| test | `forge test` (Foundry, solc 0.8.26, EVM `cancun`) |
| build the site | `node web/build.mjs` |

## Rules specific to this repo

- A range `r` covers ticks `r * rangeWidth` up to but not including `(r + 1) * rangeWidth`. The position's upper tick is exclusive, so `beforeAddLiquidity` checks `rangeOf(tickUpper - 1)`. `test_aPositionEndingWhereALeasedRangeBeginsIsNotInThatRange` and the two tests after it guard this. Do not go back to `rangeOf(tickUpper)`.
- Exclusivity is checked against the address that calls the `PoolManager` (a router or a contract), not the person behind it. Do not describe a lease as belonging to a person.
- The rent is a v4 `donate` of currency1, which pays whoever has liquidity in range when `settleRent` runs, and reverts with the pool's `NoLiquidityToReceiveFees` while none is in range. The tests pin both. Do not describe it as paid to the providers present during the lease.
- `rentPerSecond` is in raw units of currency1. `minTerm` and `maxTerm` are seconds and bound each purchase, not the total: renewals add to the time left and stack past `maxTerm`. The price is fixed and there is no bidding.
- Terms are per pool and final once the pool exists. Do not add a way to change them.
- The hook has no owner, pause or upgrade path. Do not add one.

Run `forge test` before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/range-rent/issues
- Questions and ideas: https://github.com/nirholas/range-rent/discussions
- Security issues: report privately at https://github.com/nirholas/range-rent/security/advisories/new, never in a public issue.


---

📡 Signals: [free trading signals — daily picks](https://194-242-56-10.sslip.io/m/gh)
