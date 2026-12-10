# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

LiquidityFloor is a Uniswap v4 hook that makes each liquidity provider keep a fixed fraction of what they add to a pool in place until a pool-wide unlock date, enforced per position so no provider's exit depends on anyone else's.

- Homepage: https://liquidity-floor.pages.dev
- Source: https://github.com/nirholas/liquidity-floor
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/LiquidityFloorHook.sol`: the hook (callbacks `afterInitialize`, `afterAddLiquidity`, `beforeRemoveLiquidity`; mask `0x1600`).
- `src/base/`: `ForgeHook` (OpenZeppelin `BaseHook` plus metadata), `ForgeMetadata`, `PoolConfigurable` (per-pool `configure`, locked once the pool exists).
- `src/libraries/Chains.sol`, `src/interfaces/IHookMetadata.sol`: PoolManager address book and the on-chain metadata interface.
- `test/LiquidityFloorHook.t.sol`: hook tests (including a fuzz test).
- `test/LiquidityFloorHook.invariant.t.sol`: stateful invariant suite. Adds, removes, swaps and warps across eight positions and checks the ledger against the PoolManager, the floor in the pool itself, the commitment formula, and every removal verdict.
- `script/Deploy.s.sol`: mines a CREATE2 salt and deploys with the chain's `PoolManager`.
- `hook.json`: generated manifest that `specURI()` points at. `web/`: the static site (`node web/build.mjs`, output in the gitignored `web/dist`). `docs/`: deploying and integrating notes.
- `lib/`: git submodules (forge-std, v4-core, v4-periphery, uniswap-hooks, openzeppelin-contracts).

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/liquidity-floor
cd liquidity-floor
```

## Commands

| Task | Command |
|---|---|
| build | `forge build` |
| test | `forge test` |
| build the site | `node web/build.mjs` |

There is no npm install step: `package.json` only holds metadata and script aliases.

## Rules for this repo

- The hook has no owner and no admin function. Do not add one.
- `configure` terms are final once the pool exists. Keep that property.
- Compute the address mask from `getHookPermissions()` (`0x1600`) and keep `script/Deploy.s.sol` `FLAGS` equal to it.
- Never claim a deployment: `hook.json` addresses are deterministic and have no code at them.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Commit messages follow Conventional Commits (`type(scope): summary`), matching the existing history.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/liquidity-floor/issues
- Questions and ideas: https://github.com/nirholas/liquidity-floor/discussions
- Security issues: report privately at https://github.com/nirholas/liquidity-floor/security/advisories/new, never in a public issue.
