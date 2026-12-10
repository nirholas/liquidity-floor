# LiquidityFloor

LiquidityFloor is a Uniswap v4 hook that makes each liquidity provider keep a fixed fraction of what they add to a pool in place until a pool-wide unlock date, enforced per position so no provider's exit depends on anyone else's.

**Unaudited.** No third party has reviewed this code. This repository publishes no deployed address: the deterministic addresses in `hook.json` have no code at them, so you mine a salt and deploy your own copy.

- **Site:** https://liquidity-floor.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/LiquidityFloorHook.sol`](src/hooks/LiquidityFloorHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `afterInitialize`, `afterAddLiquidity`, `beforeRemoveLiquidity` (3 of 14) |
| Address mask | `0x1600` (`AFTER_INITIALIZE` 1<<12, `AFTER_ADD_LIQUIDITY` 1<<10, `BEFORE_REMOVE_LIQUIDITY` 1<<9) |
| Pool fee | Untouched. It does not override the fee and works with any fee tier. |
| Funds | None held, none taken. No return-delta flags are set, so it never changes what a caller owes or receives. Its storage is accounting only. |
| Pools served | Any number. Each pool key is configured separately with its own `floorBps` and `unlockTimestamp`. |
| Commitment unit | Pool liquidity units (`L`), not token amounts or their value. |
| Admin | None. No owner, no pause, no upgrade path. |

## What it does not do

- It does not lock whole positions. A provider may withdraw down to `floorBps` of everything that position has ever added, and the rest only after the unlock.
- It does not restrict swaps, charge fees, or stop a provider from ceasing to quote. It only blocks removals that would leave a position below its own commitment.
- It does not hold a pool-wide minimum. One provider's withdrawal never changes what another may withdraw.
- It does not accept a pool it was not configured for: initializing such a pool is rejected.
- It does not measure the value of what is committed. The floor is in liquidity units, so the token amounts behind it move with the pool price.
- It does not give a pooled router per-user commitments. The position key is the address that called `modifyLiquidity`, the tick range and the salt.

## How it works

A new pool has a bootstrapping problem that is really a credibility problem. Swappers cannot tell the difference between liquidity that intends to stay and liquidity that will leave the moment the pool is quoted by an aggregator, and the second kind is indistinguishable from the first right up until it is gone. The published answers lock whole positions for a term.

That works and it is also badly mispriced: a provider who would happily commit a third of their capital for six months has to choose between committing all of it and committing none. Term locks therefore select for the providers least sensitive to the lock, which is not the same set as the providers most useful to the pool. This hook takes the commitment as a *fraction*.

Configure `floorBps` and `unlockTimestamp`, and thereafter each position may freely withdraw down to `floorBps` of everything it has ever added, with the remainder released at the unlock. Adding more liquidity raises your own floor proportionally, so topping up is never a trap: you keep the same ratio of free to committed capital that you signed up for. The design is deliberately race-free, which is the property that distinguishes it from a pool-wide minimum.

A floor expressed as "total pool liquidity must stay above X" is a bank run waiting to happen: it is satisfiable by whoever withdraws first and binding only on whoever is last, so rational providers race for the exit precisely when the pool most needs them. Holding each position to its own commitment removes the race entirely. Nothing another provider does can change what you are allowed to withdraw.

The hook takes no fee, holds no funds and has no privileged role. It cannot stop a provider from ceasing to quote, only from removing committed liquidity, and it does not restrict swaps at all. Position identity is the v4 position key: the address that called `modifyLiquidity` on the `PoolManager` (in practice a position manager or a router), the tick range, and the caller's salt.

Two providers sharing one position manager therefore share a commitment only if they also share a salt, which position managers do not do. Prior art: `LiquidityLock`, `Timelock Addition` and `LockingLiquidity` all lock positions wholesale for a term. Fractional, per-position, top-up-safe commitments are the contribution here.

## Prior art

LiquidityLock, Timelock Addition and LockingLiquidity all lock positions wholesale for a term. Fractional, per-position, top-up-safe commitments are the contribution here, along with the observation that a pool-wide minimum is a bank run rather than a floor.

## Where it does not help

The commitment binds the v4 position key, which is the address that called modifyLiquidity. A provider who routes through a position manager that pools many users under one key would share a commitment with them; every mainstream position manager gives each position its own key, but a custom router need not.

## Using it

The constructor takes one argument, the chain's Uniswap v4 `PoolManager`. The address must carry the `0x1600` permission bits, so it is deployed with a mined CREATE2 salt (`script/Deploy.s.sol` mines it and resolves the `PoolManager` from the chain id).

Uniswap v4 removed `hookData` from `initialize`, so per-pool parameters arrive out of band. Call `configure` for a pool key whose pool does not exist yet, then initialize. Once the pool exists the terms are final. Until then anyone can call `configure` again for the same key and replace them, so configure and initialize in one transaction (or read `configOf` right before you initialize).

```solidity
LiquidityFloorHook hook = new LiquidityFloorHook{salt: salt}(poolManager);

hook.configure(
    key,
    LiquidityFloorHook.Config({
        floorBps: 3000,                                // 30% of each position stays in
        unlockTimestamp: uint64(block.timestamp + 180 days)
    })
);

poolManager.initialize(key, startingSqrtPriceX96);
```

With those terms a position that adds 1,000 liquidity can withdraw 700 straight away and the other 300 only after the unlock. Adding another 1,000 later raises that position's committed amount to 600.

### Parameters

| Parameter | Type | Units |
| --- | --- | --- |
| `floorBps` | `uint16` | basis points (`10000` = 100%), must be 1 to 10000 |
| `unlockTimestamp` | `uint64` | unix seconds, must be in the future when `configure` is called |

Read-only helpers: `committedLiquidity(id, position)`, `withdrawableLiquidity(id, position)` and `positionKey(owner, tickLower, tickUpper, salt)`.

## What it reverts with

| Error | Meaning |
| --- | --- |
| `CommitmentBreached(uint256,uint256)` | The withdrawal would take the position below its commitment. |
| `InvalidFloor()` | `floorBps` was zero (no commitment) or above 100%. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |
| `UnlockInThePast()` | The unlock must be in the future at configuration time, or the commitment means nothing. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 3 of the fourteen:

- `afterInitialize`
- `afterAddLiquidity`
- `beforeRemoveLiquidity`

Mask: `0x1600`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # LiquidityFloor
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # lp-economics, commitment, launch, rug-resistance
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/liquidity-floor
cd liquidity-floor
forge build
forge test
```

Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage). The tests were run with Foundry 1.10.1.

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** The hook extends OpenZeppelin's `BaseHook` from the `uniswap-hooks` library and is tested against a real `PoolManager`. No third party has reviewed it. Read "where it does not help" above before putting money behind it.

Not affiliated with Uniswap Labs.

## FAQ

### What is the LiquidityFloor hook?

A Uniswap v4 hook (`LiquidityFloorHook`) that records how much liquidity each position has added and rejects any removal that would take that position below `floorBps` of its cumulative additions before `unlockTimestamp`. After the unlock nothing is committed.

### How is it different from a liquidity lock?

Lockers such as `LiquidityLock`, `Timelock Addition` and `LockingLiquidity` hold a whole position for a term. Here the provider commits a fraction: with `floorBps = 3000` they can pull 70% of a position at any time and the other 30% waits for the unlock. See "Prior art" above.

### Why is the commitment per position and not pool-wide?

A pool-wide minimum ("total liquidity must stay above X") can be satisfied by whoever exits first and binds only the last provider, so providers race for the exit. A per-position floor depends only on that position's own history, so nothing another provider does changes what you may withdraw.

### What happens when I add more liquidity?

Your commitment rises in proportion. It is computed as cumulative additions times `floorBps` divided by 10,000, rounded down, so the free-to-committed ratio you signed up for is unchanged. Liquidity you already removed still counts in the cumulative total.

### What happens at the unlock timestamp?

`committedLiquidity` returns zero from `unlockTimestamp` onward, so every position may withdraw everything. There is no function to extend or end the commitment early, and no owner.

### Can the terms be changed after the pool exists?

No. `configure` reverts with `PoolAlreadyInitialized` once the pool exists in the `PoolManager`. Before that it has no one-shot guard, so anyone can call it again for the same key and overwrite the terms. Configure and initialize in one transaction, or check `configOf` first. A key you do not want can be abandoned by choosing a different tick spacing, which is a different pool id.

### Which permission bits does it need?

`afterInitialize`, `afterAddLiquidity` and `beforeRemoveLiquidity`: mask `0x1600`. The `PoolManager` rejects a pool whose hook address does not carry exactly those bits, which is why deployment mines a CREATE2 salt.

### Does it take a fee or restrict swaps?

No. It sets no fee, claims no swap callback and no return-delta flag, and holds no tokens.

### Is it audited or deployed?

It is unaudited, and this repository lists no live deployment. Run `forge test` for the 10 unit tests (one is a 512-run fuzz test) and the stateful invariant suite in `test/LiquidityFloorHook.invariant.t.sol`, which checks across random sequences of adds, removals, swaps and time jumps that the hook's ledger matches the PoolManager, no position drops below its floor before the unlock, and every removal is allowed or blocked exactly as the floor implies. Then deploy with `script/Deploy.s.sol`, which takes only the `PoolManager` for the current chain.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/liquidity-floor/issues) or [start a discussion](https://github.com/nirholas/liquidity-floor/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
