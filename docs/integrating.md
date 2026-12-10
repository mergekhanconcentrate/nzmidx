# Integrating RangeRent

## From Solidity

```solidity
import {RangeRentHook} from "range-rent/src/hooks/RangeRentHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

// The constructor takes only the PoolManager. Deploy with script/Deploy.s.sol, which mines the CREATE2 salt for
// the 0x1800 bits.
//
// Terms are per pool and fixed before the pool exists. Configure and initialize in the same transaction.
hook.configure(key, RangeRentHook.Config({
    rangeWidth: 600,       // ticks per range: a whole number of the pool's tickSpacing (60 here)
    rentPerSecond: 1e12,   // raw units of currency1 per second
    minTerm: 1 hours,      // the shortest a single lease purchase may be
    maxTerm: 7 days        // the longest a single lease purchase may be
}));
poolManager.initialize(key, startingSqrtPriceX96);

// The lessee must be the contract that adds the liquidity, because exclusivity is checked against the address
// that calls the PoolManager. That contract holds currency1 and approves it to the hook, then:
int256 range = hook.rangeOf(tick, 600);   // the range index (negative below tick 0), or pick one directly
hook.lease(key, range, 1 days);           // pays 86400 * 1e12 of currency1
// ... and adds a position that stays within ticks [range * 600, (range + 1) * 600).

// Anybody sends the collected rent to the pool's providers.
hook.settleRent(key);
```

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("range-rent");
const address = hookAddress("range-rent", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "RangeRent"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **The lessee is whoever calls the `PoolManager`.** A router that adds liquidity for many users makes the lease shared by all of them. Use a contract that is the lessee itself.
- **A lease does not evict.** Liquidity already in the range stays and its owner can still remove it. Only new adds are checked.
- **Renewals stack.** A renewal adds its term to the time left, so `maxTerm` bounds one purchase and not the total, and a holder who renews before expiry is never contestable.
- **The rent goes to whoever is in range when `settleRent` runs.** A provider who arrives just before can take most of it, and while nothing is in range `settleRent` reverts with the pool's `NoLiquidityToReceiveFees`.
- **A position can touch at most 32 ranges**, and the position's upper tick is exclusive.
- **`hookData` is ignored** and rent must be paid in a currency1 that is a plain ERC-20 (no fee-on-transfer, no native).
- **Configure before you initialize.** The parameters are fixed for the pool's lifetime, and a pool the hook was never configured for cannot be created at all.
- **Anyone can configure a key that has no pool yet.** If someone front-runs your configuration with terms you did not want, pick a different `tickSpacing` and configure that instead. It is a different pool id and it costs them their gas.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://range-rent.pages.dev.


---

[📡 free trading signals — daily picks](https://194-242-56-10.sslip.io/m/gh)
