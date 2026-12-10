> 📊 **free trading signals — daily picks** · [daily picks](https://194-242-56-10.sslip.io/m/gh)

# RangeRent

RangeRent is a Uniswap v4 hook that gives one address exclusive use of a tick range in a pool. During the lease, any other address trying to add liquidity that overlaps that range is rejected, which is how it blocks just-in-time liquidity there. Rent is paid in the pool's currency1 and donated to the pool's liquidity providers. The hook has no owner. It is **unaudited**.

- **Site:** https://range-rent.pages.dev
- **Contract:** [`src/hooks/RangeRentHook.sol`](src/hooks/RangeRentHook.sol)
- **Catalogue:** the [HookForge](https://hookforge.pages.dev) collection this hook was spun out of
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `afterInitialize` rejects a pool that has no configuration, and `beforeAddLiquidity` rejects an add that overlaps a range somebody else holds. Flag mask `0x1800`. Swaps, removals and donations are not touched. |
| Ranges | The tick line is divided into ranges of `rangeWidth` ticks. Range `r` covers ticks from `r * rangeWidth` up to but not including `(r + 1) * rangeWidth`, so with a width of 600, range 0 is ticks 0 to 599 and range -1 is ticks -600 to -1. `rangeOf(tick, width)` returns the index of a tick. |
| Lease | `lease(key, range, term)` rents one range for `term` seconds. It pulls `rentPerSecond * term` of currency1 from the caller and records the caller as the holder. Only a vacant range, an expired one, or your own can be leased, and only in a pool that already exists. |
| Exclusivity | Checked on every add against the address that calls the pool. A position is checked against every range it touches, and a position touching more than 32 is refused. |
| Rent | Held in the hook as `pendingRent` until anyone calls `settleRent(key)`, which donates all of it to the pool as currency1 fee growth. |
| Price | The pool's fixed `rentPerSecond`, the same for everybody. There is no bidding. |
| Fees | The hook takes none and does not touch swaps. |
| Pools served | Any number, each with its own terms, set with `configure` before the pool exists. |
| Admin | None. No owner, pause switch, fee switch or upgrade path. |

## What it does not do

- **It does not evict anyone.** A lease stops new liquidity in the range. Liquidity already there stays, and its owner can still remove it. Only adds are checked.
- **It does not know who is behind a router.** The hook sees the address that calls the pool, which for a router-carried add is the router. The lessee has to be a contract that both calls `lease` and adds the liquidity, and a lease taken by a shared router is shared by everybody using it.
- **It does not run an auction.** The rent is a fixed rate and the first caller to take a vacant range holds it. Nobody can outbid a holder, and a holder who renews before the lease ends is never contestable.
- **It does not cap how long a range can be held.** `minTerm` and `maxTerm` apply to each purchase. A renewal adds to the time left, so several maximum-length purchases stack.
- **It does not refund rent.** There is no way to end a lease early or sell it back.
- **It does not pay the rent to the providers who were there during the lease.** The rent is a v4 donation, which pays whoever has liquidity in range at the moment `settleRent` is called. A provider who arrived a moment before can take most of it. A test pins this.
- **It does not settle while nothing is in range.** `settleRent` reverts until some liquidity is in range, and the rent waits.
- **It does not protect unleased ranges.** They stay open to everyone, so just-in-time liquidity still works in any range nobody holds.
- **It does not take native currency.** Rent is paid in currency1 and must be an ERC-20 that transfers exactly what is asked.

## How it works

Concentrated liquidity is a commons. Anybody may add to any range at any time, and the moment a range becomes profitable everybody piles into it, which is how just-in-time liquidity works: watch for a large swap, add liquidity for one block at exactly the right ticks, take a share of the fee, and withdraw. The capital was never at risk and it collected as though it had been.

The providers who sat in that range through the quiet week are diluted by somebody who arrived for one transaction. The usual defences tax the symptom: a fee that punishes short-lived positions, a lock-up, a tenure weight. They penalise legitimate providers who happen to leave, and they do not stop the strategy where the payoff scales with the swap and the penalty does not.

This removes the commons instead. A range can be leased, and while it is leased nobody but the lessee may add liquidity to it. The lease is bought for a period at the pool's fixed rent per second, and the first to take a vacant range holds it.

In a leased range just-in-time liquidity is not made expensive; it is made impossible, because the attacker cannot add at the ticks that matter. The rent goes to the pool, donated to whoever is providing when it settles. So a provider who wants to be alone in a range pays for the privilege, and the payment goes to the providers who are sharing the rest of the pool with them.

Unleased ranges stay a commons, which is the point: a pool wearing this hook is not closed, it is one where the ranges worth defending can be defended.

## Prior art

Just-in-time liquidity is well documented, and the usual defences penalise it after the fact: time-weighted fee shares, withdrawal delays and lock-ups. Auction-managed AMMs (the am-AMM proposal) sell the right to set a pool's fee. Renting exclusive *provision* rights to a tick range, so that nobody else may add liquidity there at all, is what this hook adds.

## Where it does not help

Exclusivity is enforced against the address that calls the pool, which for a router-carried position is the router rather than the person behind it, so a lessee has to provide through an address they control and a lease taken out on a shared router is shared with everybody using it. Beyond that, exclusivity is genuine and so is its cost: a leased range holds only one provider's capital, so a pool whose best ranges are all leased is thinner than one where anybody could join. Leases are fixed-term rather than continuously contestable, so an incumbent holds their range until it expires however valuable it becomes; the term is the pool's choice and a long one is a long monopoly. Renewals add to the time left and the term limits apply to each purchase, so an incumbent who renews before expiry is never contestable, and the rent is the pool's fixed rate per second with no bidding, so the first to take a vacant range holds it. A lease stops new liquidity and does not evict what is already in the range. Rent reaches providers through `donate`, which credits whoever is in range when `settleRent` is called rather than through the lease, so a provider who arrived a moment before can take most of it, and while nothing is in range `settleRent` reverts and the rent waits. The rent token is currency1 and must be an ERC-20 that transfers exactly the amount asked. And a lessee who leaves their range empty has bought silence rather than liquidity, which is a legitimate thing to buy and worth knowing is possible.

## Using it

The constructor takes only the `PoolManager`. The terms are set per pool, with `configure`, before the pool exists, because Uniswap v4 removed `hookData` from `initialize`. Anyone can configure a pool key that has no pool yet and nobody can change it afterwards, so configure and initialize together.

```solidity
RangeRentHook hook = new RangeRentHook{salt: salt}(poolManager);

PoolKey memory key = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));

hook.configure(
    key,
    RangeRentHook.Config({
        rangeWidth: 600,       // ticks per range, a whole number of the pool's tick spacings (60 here)
        rentPerSecond: 1e12,   // raw units of currency1 per second: 0.0864 of an 18 decimal token per day
        minTerm: 1 hours,      // the shortest a single lease purchase may be
        maxTerm: 7 days        // the longest a single lease purchase may be
    })
);
poolManager.initialize(key, startingSqrtPriceX96);

// The lessee is the contract that will add the liquidity. It holds currency1 and approves it to the hook.
hook.rentFor(key, 1 days);        // what a day costs: 86400 * 1e12
hook.lease(key, 0, 1 days);       // msg.sender now holds ticks 0 to 599 for a day
hook.heldBy(key, 0);              // (holder, expiresAt), or (address(0), 0) once vacant

// The same contract adds liquidity. A position over [0, 600) is exactly range 0.
// Any other address adding a position that touches ticks 0 to 599 now reverts.

// Anybody sends the collected rent to the pool's providers.
hook.settleRent(key);
```

### Worked example

With the terms above, a position over `[-600, 0)` touches only range -1, a position over `[0, 600)` touches only range 0, and one over `[-600, 600)` touches both. If range 0 is leased to `alice`, an add to `[-600, 0)` from anyone succeeds, and an add to `[0, 600)` or `[-600, 600)` from anyone but `alice` reverts. A position over `[-9600, 9600)` touches 32 ranges and is the widest the hook accepts. If `alice` leases range 0 for 7 days and renews for 7 days when 1 day is left, she holds it for 13 more days and pays for 14.

### Parameters

| Parameter | Type | Units and limits |
| --- | --- | --- |
| `rangeWidth` | `int24` | Ticks. Above 0 and a whole number of the pool key's tick spacings, otherwise `InvalidRangeWidth()`. |
| `rentPerSecond` | `uint128` | Raw units of currency1 per second. Above 0, otherwise `InvalidTerms()`. |
| `minTerm` | `uint32` | Seconds. Above 0, otherwise `InvalidTerms()`. |
| `maxTerm` | `uint32` | Seconds. At least `minTerm`, otherwise `InvalidTerms()`. |
| `range` | `int256` | A range index, as `rangeOf(tick, rangeWidth)` returns it. Any value is accepted, including ranges outside the tick space, which cost rent and protect nothing. |
| `term` | `uint32` | Seconds. Between `minTerm` and `maxTerm`, otherwise `TermOutOfRange(minTerm, maxTerm)`. |

## What it reverts with

v4 wraps a hook's reverts, so a rejected add reaches the caller inside the `PoolManager`'s wrapper error. A `settleRent` with nothing in range reverts with the pool's own `NoLiquidityToReceiveFees()`, which is not in this list.

| Error | Meaning |
| --- | --- |
| `CallbackNotPoolManager()` | Only the `PoolManager` may drive the unlock callback. |
| `InvalidRangeWidth()` | A range narrower than the tick spacing, or not a whole number of them, cannot be a range. |
| `InvalidTerms()` | A rent of zero would make exclusivity free, and terms must be a real interval. |
| `NothingToSettle()` | There is nothing to settle. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |
| `PoolNotInitialized()` | The pool does not exist, so there is no range anybody could provide in and no pool to donate the rent to. |
| `PositionTooWide()` | A position spanning more ranges than this cannot be checked within a sensible gas budget. |
| `RangeLeased(address,uint64)` | Somebody else holds this range until `until`. |
| `RangeNotYours(int256,address)` | The position overlaps a range leased to somebody else. |
| `SafeCastOverflowedIntToUint(int256)` | An int value doesn't fit in a uint of `bits` size. |
| `SafeERC20FailedOperation(address)` | An operation with an ERC-20 token failed. |
| `TermOutOfRange(uint32,uint32)` | The requested term is outside what this pool leases. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 2 of the fourteen:

- `afterInitialize`
- `beforeAddLiquidity`

Mask: `0x1800`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # RangeRent
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # liquidity, jit-defence, exclusivity, concentrated, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/range-rent
cd range-rent
forge build
forge test
```

Foundry (the tests here run on 1.10.1), Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain. The constructor takes only the `PoolManager`, so the script needs no other terms: they are set per pool with `configure`. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** Tested against a real `PoolManager` (30 tests, including that a position ending where a leased range begins is allowed, that the rent goes to whoever is in range when it is settled, and that renewals stack past `maxTerm`), but no third party has reviewed it. No deployment is recorded in this repository: `hook.json` lists none. Read "what it does not do" and "where it does not help" before putting money behind it.

Not affiliated with Uniswap Labs.

## FAQ

### What is RangeRent?

It is a Uniswap v4 hook that sells exclusive rights to add liquidity to a tick range. One address leases a range for a fixed term at the pool's rent per second, and while the lease runs no other address can add liquidity that overlaps it. The rent is donated to the pool's liquidity providers. It has no owner.

### How does it block just-in-time liquidity?

A just-in-time provider adds liquidity at the ticks around the current price for one block and removes it after the swap. In `beforeAddLiquidity` the hook checks every range the new position touches and reverts if one is leased to a different address. The check covers leased ranges only: a range nobody holds stays open to everyone, so the defence is as wide as the ranges somebody is paying to hold.

### Which address counts as the lessee?

The address that calls the `PoolManager`, which for a router-carried add is the router and not the person behind it. The lessee therefore has to be a contract that calls `lease` itself, holds and approves the rent token, and also adds the liquidity. A lease taken by a shared router is exclusive to everybody using that router.

### How is the rent priced, and can I be outbid?

The rent is `rentPerSecond * term` of currency1, the same for everyone. There is no bidding. The first caller to take a vacant or expired range holds it for the term, and nobody can take it from them mid-term. `rentFor(key, term)` returns the price.

### What happens when a lease ends or is renewed?

When `expiresAt` passes the range reads as vacant (`heldBy` returns `address(0)`) and anyone may lease it. The holder can renew at any time, and a renewal adds its term to the time left rather than restarting it. `minTerm` and `maxTerm` apply to each purchase, not to the total, so renewing before expiry can hold a range for longer than `maxTerm`, and an incumbent who always renews in time is never contestable.

### Does a lease remove the liquidity already in the range?

No. It stops new additions only. Existing positions stay and their owners can still remove them, and swaps, removals and donations are never checked.

### Where does the rent go?

Into `pendingRent`, which anyone can send to the pool with `settleRent(key)` as a v4 donation in currency1. A donation pays whoever has liquidity in range when it is made, not the providers present during the lease, so a provider who arrives just before can take most of it. If nothing is in range `settleRent` reverts and the rent waits.

### Is it audited, and can anyone take the rent?

It is unaudited. The hook has no owner, pause switch or upgrade path and no function pays rent to a specific address: it only ever leaves the hook as a donation to the pool.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/range-rent/issues) or [start a discussion](https://github.com/nirholas/range-rent/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->


---

**📡 free trading signals — daily picks** → https://194-242-56-10.sslip.io/m/gh
