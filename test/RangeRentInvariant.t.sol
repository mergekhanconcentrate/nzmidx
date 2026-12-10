// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RangeRentHook} from "src/hooks/RangeRentHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/**
 * @title RangeRentHandler
 * @notice Drives two pools on one RangeRentHook through random sequences of leases, renewals, adds, removes, swaps,
 * rent settlements and the passage of time, and keeps an independent model of every lease and every unit of rent.
 *
 * @dev The accounts that provide liquidity are three routers, because the hook enforces exclusivity against the
 * address that calls the pool. Each router leases for itself (pranked), so the lessee and the provider are the same
 * address, which is the arrangement the hook documents. A fourth, ordinary account leases without ever providing.
 * The handler pays for every position and every swap, so the routers' rent-token balances move only by rent.
 *
 * Every action predicts its own outcome from the model before it runs and records a violation when the hook disagrees,
 * in either direction: a refused call the model allowed is as much a failure as an allowed call the model refused.
 */
contract RangeRentHandler is CommonBase, StdCheats, StdUtils {
    using StateLibrary for IPoolManager;

    struct ModelLease {
        address holder;
        uint64 expiresAt;
    }

    struct Position {
        uint8 pool;
        uint8 router;
        int24 lower;
        int24 upper;
        bytes32 salt;
        uint128 liquidity;
    }

    RangeRentHook public immutable hook;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable swapRouter;
    IERC20 public immutable token0;
    IERC20 public immutable rentToken;

    PoolKey[2] internal keys;
    int24[2] public widths;
    uint128[2] public rates;
    uint32 public immutable minTerm;
    uint32 public immutable maxTerm;

    /// @notice Index 0 to 2 are routers that provide; index 3 is an account that only leases.
    address[4] public actors;
    PoolModifyLiquidityTest[3] public routers;

    /// @notice Ranges the handler leases and positions can touch, per pool.
    int256 public constant LOWEST_RANGE = -6;
    int256 public constant HIGHEST_RANGE = 6;

    mapping(uint256 => mapping(int256 => ModelLease)) internal model;
    uint64 public latestExpiry;

    uint256[2] public rentIn;
    uint256[2] public rentDonated;
    mapping(address => uint256) public rentPaid;
    mapping(address => uint256) public startingBalance;

    Position[] internal positions;
    uint256 internal saltNonce;

    /// @notice Violations, each recorded the moment the hook disagreed with the model.
    bool public leaseOutcomeWrong;
    bool public leaseTermsWrong;
    bool public leaseChargeWrong;
    bool public blockedAddWentThrough;
    bool public allowedAddWasRefused;
    bool public removeWasRefused;
    bool public settleOutcomeWrong;
    bool public donationWrong;

    /// @notice Coverage, so a run that never reached a path fails loudly instead of passing vacuously.
    uint256 public calls;
    uint256 public leases;
    uint256 public renewals;
    uint256 public takeovers;
    uint256 public leasesRefusedAsHeld;
    uint256 public leasesRefusedForTerm;
    uint256 public holderAddsInTheirRange;
    uint256 public commonsAdds;
    uint256 public blockedAdds;
    uint256 public tooWideRefused;
    uint256 public removes;
    uint256 public removesFromSomebodyElsesRange;
    uint256 public swaps;
    uint256 public settles;
    uint256 public settlesWithNothingInRange;

    constructor(
        RangeRentHook hook_,
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        PoolKey memory keyA,
        PoolKey memory keyB,
        uint32 minTerm_,
        uint32 maxTerm_
    ) {
        hook = hook_;
        manager = manager_;
        swapRouter = swapRouter_;
        keys[0] = keyA;
        keys[1] = keyB;
        token0 = IERC20(Currency.unwrap(keyA.currency0));
        rentToken = IERC20(Currency.unwrap(keyA.currency1));
        minTerm = minTerm_;
        maxTerm = maxTerm_;
        for (uint256 p = 0; p < 2; p++) {
            (int24 width, uint128 rate,,) = hook_.configOf(keys[p].toId());
            widths[p] = width;
            rates[p] = rate;
        }

        deal(address(token0), address(this), 1e36);
        deal(address(rentToken), address(this), 1e36);
        token0.approve(address(swapRouter_), type(uint256).max);
        rentToken.approve(address(swapRouter_), type(uint256).max);

        for (uint256 i = 0; i < 3; i++) {
            routers[i] = new PoolModifyLiquidityTest(manager_);
            actors[i] = address(routers[i]);
            token0.approve(address(routers[i]), type(uint256).max);
            rentToken.approve(address(routers[i]), type(uint256).max);
        }
        actors[3] = address(0x51E7CE);
        for (uint256 i = 0; i < 4; i++) {
            deal(address(rentToken), actors[i], 1e30);
            startingBalance[actors[i]] = 1e30;
            vm.prank(actors[i]);
            rentToken.approve(address(hook_), type(uint256).max);
        }
    }

    modifier counted() {
        calls++;
        _;
    }

    function key(uint256 p) external view returns (PoolKey memory) {
        return keys[p];
    }

    function modelOf(uint256 p, int256 range) external view returns (address holder, uint64 expiresAt) {
        ModelLease memory standing = model[p][range];
        if (standing.holder == address(0) || standing.expiresAt <= block.timestamp) return (address(0), 0);
        return (standing.holder, standing.expiresAt);
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    // --- leasing ------------------------------------------------------------

    function lease(uint256 poolSeed, uint256 actorSeed, int256 range, uint256 term) external counted {
        uint256 p = poolSeed % 2;
        address who = actors[actorSeed % 4];
        range = bound(range, LOWEST_RANGE, HIGHEST_RANGE);
        // Mostly legal terms, with a margin either side so the term check is exercised too.
        uint32 t = uint32(bound(term, minTerm / 2, uint256(maxTerm) * 6 / 5));
        _lease(p, who, range, t);
    }

    /// @dev A holder topping up a lease they still hold, which must add to the time left rather than restart it.
    function renew(uint256 poolSeed, int256 range, uint256 term) external counted {
        uint256 p = poolSeed % 2;
        range = bound(range, LOWEST_RANGE, HIGHEST_RANGE);
        ModelLease memory standing = model[p][range];
        if (standing.holder == address(0) || standing.expiresAt <= block.timestamp) return;
        _lease(p, standing.holder, range, uint32(bound(term, minTerm, maxTerm)));
    }

    /// @dev Somebody other than the holder trying to take a range mid-term, which must always be refused.
    function contest(uint256 poolSeed, int256 range, uint256 actorSeed, uint256 term) external counted {
        uint256 p = poolSeed % 2;
        range = bound(range, LOWEST_RANGE, HIGHEST_RANGE);
        ModelLease memory standing = model[p][range];
        if (standing.holder == address(0) || standing.expiresAt <= block.timestamp) return;
        address who = actors[actorSeed % 4];
        if (who == standing.holder) who = actors[(actorSeed % 4 + 1) % 4];
        _lease(p, who, range, uint32(bound(term, minTerm, maxTerm)));
    }

    /// @dev Somebody other than a provider leasing a range that provider is already in, which must not evict them.
    function leaseUnderAPosition(uint256 indexSeed, uint256 actorSeed, uint256 term) external counted {
        if (positions.length == 0) return;
        Position memory pos = positions[indexSeed % positions.length];
        address who = actors[(uint256(pos.router) + 1 + actorSeed % 3) % 4];
        _lease(pos.pool, who, hook.rangeOf(pos.lower, widths[pos.pool]), uint32(bound(term, minTerm, maxTerm)));
    }

    function _lease(uint256 p, address who, int256 range, uint32 t) internal {
        ModelLease memory standing = model[p][range];
        bool live = standing.holder != address(0) && standing.expiresAt > block.timestamp;
        bool termOk = t >= minTerm && t <= maxTerm;
        bool heldByOther = live && standing.holder != who;
        uint256[2] memory before = [rentToken.balanceOf(who), hook.pendingRent(keys[p].toId())];

        vm.prank(who);
        try hook.lease(keys[p], range, t) {
            if (!termOk || heldByOther) {
                leaseOutcomeWrong = true;
                return;
            }
            _recordLease(p, who, range, t, standing, before);
        } catch {
            if (termOk && !heldByOther) {
                leaseOutcomeWrong = true;
                return;
            }
            if (!termOk) leasesRefusedForTerm++;
            else leasesRefusedAsHeld++;
        }
    }

    /// @dev `before` is the lessee's rent-token balance and the pool's pending rent, read before the lease.
    function _recordLease(
        uint256 p,
        address who,
        int256 range,
        uint32 t,
        ModelLease memory standing,
        uint256[2] memory before
    ) internal {
        bool live = standing.holder != address(0) && standing.expiresAt > block.timestamp;
        uint256 rent = uint256(rates[p]) * t;
        if (before[0] - rentToken.balanceOf(who) != rent) leaseChargeWrong = true;
        if (hook.pendingRent(keys[p].toId()) - before[1] != rent) leaseChargeWrong = true;

        uint64 from = live ? standing.expiresAt : uint64(block.timestamp);
        ModelLease memory next = ModelLease({holder: who, expiresAt: from + t});

        if (live) renewals++;
        else if (standing.holder != address(0) && standing.holder != who) takeovers++;
        model[p][range] = next;
        if (next.expiresAt > latestExpiry) latestExpiry = next.expiresAt;
        leases++;

        rentIn[p] += rent;
        rentPaid[who] += rent;

        (address holder, uint64 until) = hook.heldBy(keys[p], range);
        if (holder != who || until != next.expiresAt) leaseTermsWrong = true;
    }

    // --- providing ------------------------------------------------------------

    function add(uint256 poolSeed, uint256 routerSeed, int256 lowerSeed, uint256 spanSeed, uint256 liquiditySeed)
        external
        counted
    {
        uint256 p = poolSeed % 2;
        int24 spacing = keys[p].tickSpacing;
        // Positions stay inside the leasable ranges, one to six range-widths at most, aligned to the spacing.
        int256 lowSpacings = (LOWEST_RANGE + 1) * widths[p] / spacing;
        int256 highSpacings = (HIGHEST_RANGE - 2) * widths[p] / spacing;
        int24 lower = int24(bound(lowerSeed, lowSpacings, highSpacings)) * spacing;
        int24 span = int24(int256(bound(spanSeed, 1, uint256(int256(widths[p] / spacing)) * 2))) * spacing;
        _add(p, routerSeed % 3, lower, lower + span, uint128(bound(liquiditySeed, 1e15, 1e19)));
    }

    /// @dev A lessee providing exactly the range they hold, the arrangement the hook exists to protect.
    function addToOwnRange(uint256 poolSeed, int256 range, uint256 liquiditySeed) external counted {
        uint256 p = poolSeed % 2;
        range = bound(range, LOWEST_RANGE, HIGHEST_RANGE);
        ModelLease memory standing = model[p][range];
        if (standing.expiresAt <= block.timestamp) return;
        uint256 r = 3;
        for (uint256 i = 0; i < 3; i++) {
            if (actors[i] == standing.holder) r = i;
        }
        if (r == 3) return;
        int24 lower = int24(range) * widths[p];
        _add(p, r, lower, lower + widths[p], uint128(bound(liquiditySeed, 1e15, 1e19)));
    }

    /// @dev A position spanning more ranges than the hook will check must be refused whatever is leased.
    function addTooWide(uint256 poolSeed, uint256 routerSeed, uint256 extraSeed) external counted {
        uint256 p = poolSeed % 2;
        int24 spacing = keys[p].tickSpacing;
        int24 lower = int24(LOWEST_RANGE) * widths[p];
        int24 span = int24(int256(hook.MAX_RANGES_PER_POSITION())) * widths[p]
            + int24(int256(bound(extraSeed, 1, uint256(int256(widths[p] / spacing))))) * spacing;
        _add(p, routerSeed % 3, lower, lower + span, 1e15);
    }

    function _add(uint256 p, uint256 r, int24 lower, int24 upper, uint128 liquidity) internal {
        address who = actors[r];
        int256 first = hook.rangeOf(lower, widths[p]);
        int256 last = hook.rangeOf(upper - 1, widths[p]);
        bool tooWide = uint256(last - first) >= hook.MAX_RANGES_PER_POSITION();

        bool blocked;
        bool touchesOwnLease;
        if (!tooWide) {
            for (int256 range = first; range <= last; range++) {
                ModelLease memory standing = model[p][range];
                if (standing.holder == address(0) || standing.expiresAt <= block.timestamp) continue;
                if (standing.holder == who) touchesOwnLease = true;
                else blocked = true;
            }
        }

        bytes32 salt = bytes32(++saltNonce);
        try routers[r].modifyLiquidity(
            keys[p], ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), salt), ""
        ) {
            if (tooWide || blocked) {
                blockedAddWentThrough = true;
                return;
            }
            positions.push(Position(uint8(p), uint8(r), lower, upper, salt, liquidity));
            if (touchesOwnLease) holderAddsInTheirRange++;
            else commonsAdds++;
        } catch {
            if (!tooWide && !blocked) {
                allowedAddWasRefused = true;
                return;
            }
            if (tooWide) tooWideRefused++;
            else blockedAdds++;
        }
    }

    /// @dev Leaving is never blocked, including from a range somebody else has leased since the position went in.
    function remove(uint256 indexSeed) external counted {
        if (positions.length == 0) return;
        uint256 i = indexSeed % positions.length;
        Position memory pos = positions[i];

        bool leasedToSomebodyElse;
        int256 first = hook.rangeOf(pos.lower, widths[pos.pool]);
        int256 last = hook.rangeOf(pos.upper - 1, widths[pos.pool]);
        for (int256 range = first; range <= last; range++) {
            ModelLease memory standing = model[pos.pool][range];
            if (standing.expiresAt > block.timestamp && standing.holder != actors[pos.router]) {
                leasedToSomebodyElse = true;
            }
        }

        try routers[pos.router].modifyLiquidity(
            keys[pos.pool], ModifyLiquidityParams(pos.lower, pos.upper, -int256(uint256(pos.liquidity)), pos.salt), ""
        ) {
            positions[i] = positions[positions.length - 1];
            positions.pop();
            removes++;
            if (leasedToSomebodyElse) removesFromSomebodyElsesRange++;
        } catch {
            removeWasRefused = true;
        }
    }

    /// @dev Moves the price to a tick inside the leasable ranges, so which positions are in range keeps changing.
    function swapTo(uint256 poolSeed, int256 tickSeed) external counted {
        uint256 p = poolSeed % 2;
        _swapTo(p, int24(bound(tickSeed, (LOWEST_RANGE + 1) * widths[p], (HIGHEST_RANGE - 1) * widths[p])));
    }

    /// @dev Carries the price two ranges past every position anybody can hold, then tries to settle with nobody in range.
    function swapPastEveryone(uint256 poolSeed, bool down) external counted {
        uint256 p = poolSeed % 2;
        _swapTo(p, int24(down ? (LOWEST_RANGE - 2) * widths[p] : (HIGHEST_RANGE + 2) * widths[p]));
        _settle(p);
    }

    /**
     * @dev Somebody entitled to provide at the current price does so across exactly the range the price sits in, then
     * settles: the lessee if that range is leased, anybody otherwise.
     */
    function provideAtThePriceAndSettle(uint256 poolSeed, uint256 routerSeed, uint256 liquiditySeed) external counted {
        uint256 p = poolSeed % 2;
        (, int24 tick,,) = manager.getSlot0(keys[p].toId());
        int256 range = hook.rangeOf(tick, widths[p]);
        if (range < LOWEST_RANGE || range > HIGHEST_RANGE) return;

        uint256 r = routerSeed % 3;
        ModelLease memory standing = model[p][range];
        if (standing.holder != address(0) && standing.expiresAt > block.timestamp) {
            r = 3;
            for (uint256 i = 0; i < 3; i++) {
                if (actors[i] == standing.holder) r = i;
            }
            // The lessee is the address that never provides, so nobody may provide here.
            if (r == 3) return;
        }
        int24 lower = int24(range) * widths[p];
        _add(p, r, lower, lower + widths[p], uint128(bound(liquiditySeed, 1e15, 1e19)));
        _settle(p);
    }

    function _swapTo(uint256 p, int24 target) internal {
        (, int24 tick,,) = manager.getSlot0(keys[p].toId());
        if (target == tick) return;
        bool zeroForOne = target < tick;
        try swapRouter.swap(
            keys[p],
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: -1e30, sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(target)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            swaps++;
        } catch {}
    }

    // --- rent -----------------------------------------------------------------

    function settle(uint256 poolSeed) external counted {
        _settle(poolSeed % 2);
    }

    function _settle(uint256 p) internal {
        PoolId id = keys[p].toId();
        uint256 pending = hook.pendingRent(id);
        uint128 inRange = manager.getLiquidity(id);
        (, uint256 growthBefore) = manager.getFeeGrowthGlobals(id);
        uint256 managerBefore = rentToken.balanceOf(address(manager));

        try hook.settleRent(keys[p]) {
            if (pending == 0 || inRange == 0) {
                settleOutcomeWrong = true;
                return;
            }
            settles++;
            rentDonated[p] += pending;
            (, uint256 growthAfter) = manager.getFeeGrowthGlobals(id);
            uint256 expected;
            unchecked {
                expected = growthBefore + FullMath.mulDiv(pending, FixedPoint128.Q128, inRange);
            }
            if (growthAfter != expected) donationWrong = true;
            if (rentToken.balanceOf(address(manager)) - managerBefore != pending) donationWrong = true;
            if (hook.pendingRent(id) != 0) donationWrong = true;
        } catch {
            if (pending != 0 && inRange != 0) {
                settleOutcomeWrong = true;
                return;
            }
            if (hook.pendingRent(id) != pending) settleOutcomeWrong = true;
            if (pending != 0) settlesWithNothingInRange++;
        }
    }

    function warp(uint256 secondsSeed) external counted {
        // Mostly short steps, so leases are still live when the next action lands, with the odd long one so they lapse.
        uint256 step =
            secondsSeed % 8 == 0 ? bound(secondsSeed, 1 days, 9 days) : bound(secondsSeed, 1 minutes, 6 hours);
        vm.warp(block.timestamp + step);
    }
}

/**
 * @title RangeRentInvariantTest
 * @notice Invariants for RangeRentHook across two pools sharing one hook and one rent token.
 *
 * 1. Rent is conserved: each pool's `pendingRent` is what was paid into it minus what was donated out of it, the hook
 *    holds exactly the sum of both and nothing else, and every lessee paid exactly the rate times the terms they bought.
 * 2. The hook's lease book matches an independent model of every lease, renewal and expiry.
 * 3. Exclusivity holds in both directions: nobody adds to a range leased to somebody else, and no add is refused that
 *    touches only vacant ranges and the adder's own.
 * 4. Removing liquidity is never blocked.
 * 5. Settling pays out exactly the pending rent as a donation to the liquidity in range, and refuses only when there is
 *    nothing pending or nobody in range.
 * 6. Rent is never stranded: once every lease has run out, anybody can provide at the price and settle every pool.
 *
 * forge-config: default.invariant.depth = 600
 */
contract RangeRentInvariantTest is ForgeTest {
    using StateLibrary for IPoolManager;

    RangeRentHook internal hook;
    RangeRentHandler internal handler;
    PoolKey[2] internal keys;

    uint160 internal constant FLAGS = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
    uint32 internal constant MIN_TERM = 1 hours;
    uint32 internal constant MAX_TERM = 3 days;

    function setUp() public {
        setUpForge();
        vm.warp(1_000_000);

        hook = RangeRentHook(
            deployHookTo("src/hooks/RangeRentHook.sol:RangeRentHook", FLAGS, abi.encode(address(manager)))
        );

        keys[0] = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        keys[1] = PoolKey(currency0, currency1, 500, 10, IHooks(address(hook)));
        hook.configure(
            keys[0], RangeRentHook.Config({rangeWidth: 600, rentPerSecond: 1e12, minTerm: MIN_TERM, maxTerm: MAX_TERM})
        );
        hook.configure(
            keys[1],
            RangeRentHook.Config({rangeWidth: 200, rentPerSecond: 3e11 + 7, minTerm: MIN_TERM, maxTerm: MAX_TERM})
        );
        manager.initialize(keys[0], SQRT_PRICE_1_1);
        manager.initialize(keys[1], SQRT_PRICE_1_1);

        handler = new RangeRentHandler(hook, manager, swapRouter, keys[0], keys[1], MIN_TERM, MAX_TERM);
        targetContract(address(handler));
    }

    function invariant_rentIsConserved() public view {
        IERC20 rentToken = handler.rentToken();
        uint256 held;
        for (uint256 p = 0; p < 2; p++) {
            uint256 pending = hook.pendingRent(keys[p].toId());
            assertEq(pending, handler.rentIn(p) - handler.rentDonated(p), "pending is paid in minus donated out");
            held += pending;
        }
        assertEq(rentToken.balanceOf(address(hook)), held, "the hook holds exactly the rent it owes");
        assertEq(handler.token0().balanceOf(address(hook)), 0, "and none of the other currency");
        assertEq(manager.balanceOf(address(hook), keys[0].currency1.toId()), 0, "and no claims in the pool manager");

        uint256 paid;
        for (uint256 i = 0; i < 4; i++) {
            address who = handler.actors(i);
            assertEq(
                handler.startingBalance(who) - rentToken.balanceOf(who),
                handler.rentPaid(who),
                "every lessee paid exactly the rate times the terms they bought"
            );
            paid += handler.rentPaid(who);
        }
        assertEq(paid, handler.rentIn(0) + handler.rentIn(1), "and every payment reached a pool's pot");
    }

    function invariant_theLeaseBookMatchesTheModel() public view {
        for (uint256 p = 0; p < 2; p++) {
            for (int256 range = handler.LOWEST_RANGE() - 1; range <= handler.HIGHEST_RANGE() + 1; range++) {
                (address holder, uint64 until) = hook.heldBy(keys[p], range);
                (address expectedHolder, uint64 expectedUntil) = handler.modelOf(p, range);
                assertEq(holder, expectedHolder, "the holder of every range is who the model says");
                assertEq(until, expectedUntil, "and their lease ends when the model says");
            }
        }
    }

    function invariant_theRulesWereNeverBroken() public view {
        assertFalse(handler.leaseOutcomeWrong(), "a lease was allowed or refused against the rules");
        assertFalse(handler.leaseTermsWrong(), "a lease recorded the wrong holder or expiry");
        assertFalse(handler.leaseChargeWrong(), "a lease charged something other than rate times term");
        assertFalse(handler.blockedAddWentThrough(), "liquidity went into a range leased to somebody else");
        assertFalse(handler.allowedAddWasRefused(), "an add touching only vacant or own ranges was refused");
        assertFalse(handler.removeWasRefused(), "a provider was prevented from leaving");
        assertFalse(handler.settleOutcomeWrong(), "settling succeeded or failed against the rules");
        assertFalse(handler.donationWrong(), "settling did not donate exactly the pending rent to those in range");
    }

    /// @dev The rent must always be reachable: once every lease has lapsed, providing at the price and settling empties
    /// every pot into its pool. Checked on a snapshot so the run carries on from where it was.
    function invariant_rentIsNeverStranded() public {
        uint256 snapshot = vm.snapshotState();
        vm.warp(uint256(handler.latestExpiry()) + 1);

        IERC20 rentToken = handler.rentToken();
        for (uint256 p = 0; p < 2; p++) {
            PoolId id = keys[p].toId();
            uint256 pending = hook.pendingRent(id);
            if (pending == 0) continue;

            (, int24 tick,,) = manager.getSlot0(id);
            int24 spacing = keys[p].tickSpacing;
            int24 lower = (tick / spacing) * spacing - spacing;
            if (tick < 0 && tick % spacing != 0) lower -= spacing;
            modifyLiquidityRouter.modifyLiquidity(
                keys[p], ModifyLiquidityParams(lower, lower + 3 * spacing, 1e18, bytes32("liveness")), ZERO_BYTES
            );

            uint256 managerBefore = rentToken.balanceOf(address(manager));
            hook.settleRent(keys[p]);
            assertEq(hook.pendingRent(id), 0, "the pot empties");
            assertEq(rentToken.balanceOf(address(manager)) - managerBefore, pending, "into the pool, in full");
        }
        assertEq(rentToken.balanceOf(address(hook)), 0, "and the hook is left holding nothing");

        vm.revertToState(snapshot);
    }

    function afterInvariant() public view {
        if (handler.calls() < 100) return;
        assertGt(handler.leases(), 0, "no lease was ever taken");
        assertGt(handler.renewals(), 0, "no lease was ever renewed");
        assertGt(handler.takeovers(), 0, "no lapsed range was ever taken by somebody else");
        assertGt(handler.leasesRefusedAsHeld(), 0, "no lease was ever refused because the range was held");
        assertGt(handler.leasesRefusedForTerm(), 0, "no term was ever out of range");
        assertGt(handler.holderAddsInTheirRange(), 0, "no lessee ever provided in their own range");
        assertGt(handler.commonsAdds(), 0, "nobody ever provided in the commons");
        assertGt(handler.blockedAdds(), 0, "no add was ever refused by a lease");
        assertGt(handler.tooWideRefused(), 0, "no position was ever too wide");
        assertGt(handler.removes(), 0, "nobody ever left");
        assertGt(handler.removesFromSomebodyElsesRange(), 0, "nobody ever left a range leased to somebody else");
        assertGt(handler.swaps(), 0, "the price never moved");
        assertGt(handler.settles(), 0, "rent was never settled");
        assertGt(handler.settlesWithNothingInRange(), 0, "rent was never owed while nobody was in range");
    }
}
