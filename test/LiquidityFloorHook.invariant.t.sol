// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTestNoChecks} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTestNoChecks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {ForgeTest} from "./utils/ForgeTest.sol";
import {LiquidityFloorHook} from "src/hooks/LiquidityFloorHook.sol";

/**
 * @notice Adds, partly withdraws and tops up liquidity across several positions (two owners, two ranges, two salts),
 * swaps the price through them and moves time past the unlock, keeping its own record of what each position put in
 * and took out. Every removal is predicted from that record before it is sent, and the hook must agree.
 *
 * @dev Uses v4-core's no-checks liquidity router: the checked one asserts that every removal pays out a non-zero
 * amount, which dust removals and out-of-range positions legitimately violate, and that would hide the hook's verdict.
 */
contract LiquidityFloorHandler is Test {
    using StateLibrary for IPoolManager;

    uint256 internal constant BPS = 10_000;

    LiquidityFloorHook internal immutable hook;
    IPoolManager internal immutable manager;
    PoolSwapTest internal immutable swapRouter;
    PoolKey internal key;
    PoolId internal immutable id;
    uint16 internal immutable floorBps;
    uint64 internal immutable unlockAt;

    struct Position {
        PoolModifyLiquidityTestNoChecks router;
        int24 lower;
        int24 upper;
        bytes32 salt;
    }

    Position[] internal positions;

    /// @notice What each position has put in and taken out, by this handler's own count.
    mapping(uint256 => uint256) public ghostAdded;
    mapping(uint256 => uint256) public ghostRemoved;

    // Violations: removals the hook blocked although the floor allowed them, or allowed although they broke it.
    uint256 public allowedButBlocked;
    uint256 public breachedButAllowed;

    // Coverage.
    uint256 public removalsAllowed;
    uint256 public removalsBlocked;
    uint256 public removalsAfterUnlock;

    constructor(
        LiquidityFloorHook hook_,
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        PoolModifyLiquidityTestNoChecks[2] memory routers,
        PoolKey memory key_
    ) {
        hook = hook_;
        manager = manager_;
        swapRouter = swapRouter_;
        key = key_;
        id = key_.toId();
        (floorBps, unlockAt) = hook_.configOf(id);

        int24[2] memory lowers = [int24(-600), int24(-1200)];
        int24[2] memory uppers = [int24(600), int24(0)];
        for (uint256 r = 0; r < 2; r++) {
            for (uint256 t = 0; t < 2; t++) {
                for (uint256 s = 0; s < 2; s++) {
                    positions.push(Position(routers[r], lowers[t], uppers[t], bytes32(s)));
                }
            }
        }

        address[2] memory tokens = [Currency.unwrap(key_.currency0), Currency.unwrap(key_.currency1)];
        for (uint256 i = 0; i < 2; i++) {
            MockERC20(tokens[i]).mint(address(this), 1e32);
            MockERC20(tokens[i]).approve(address(swapRouter_), type(uint256).max);
            MockERC20(tokens[i]).approve(address(routers[0]), type(uint256).max);
            MockERC20(tokens[i]).approve(address(routers[1]), type(uint256).max);
        }
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    /// @notice The key v4 files position `i` under, which is the key the hook must also use.
    function positionKeyOf(uint256 i) public view returns (bytes32) {
        Position memory p = positions[i];
        return keccak256(abi.encodePacked(address(p.router), p.lower, p.upper, p.salt));
    }

    /// @notice The floor for position `i` right now, computed from this handler's record rather than the hook's.
    function expectedCommitment(uint256 i) public view returns (uint256) {
        if (block.timestamp >= unlockAt) return 0;
        return ghostAdded[i] * floorBps / BPS;
    }

    function add(uint256 positionSeed, uint256 amountSeed) external {
        uint256 i = bound(positionSeed, 0, positions.length - 1);
        uint256 amount = bound(amountSeed, 1e9, 1e21);
        _modify(i, int256(amount));
        ghostAdded[i] += amount;
    }

    /**
     * @notice Try to remove up to everything the position holds, which often asks for more than the floor allows.
     * @param fractionBps How much of what is held to ask for, so the fuzzer reaches both sides of the floor.
     */
    function remove(uint256 positionSeed, uint256 fractionBps) external {
        (bool found, uint256 i) = _heldPosition(positionSeed);
        if (!found) return;
        uint256 held = ghostAdded[i] - ghostRemoved[i];
        uint256 amount = held * bound(fractionBps, 1, BPS) / BPS;
        _tryRemove(i, amount == 0 ? 1 : amount);
    }

    /// @notice Try to pull everything out of a position, which must fail while any of it is still committed.
    function removeEverything(uint256 positionSeed) external {
        (bool found, uint256 i) = _heldPosition(positionSeed);
        if (found) _tryRemove(i, ghostAdded[i] - ghostRemoved[i]);
    }

    /**
     * @notice Ask for exactly the free amount, or one or two units either side of it, so an off-by-one in the floor
     * check cannot hide between the fractions {remove} happens to pick.
     */
    function removeAtTheFloor(uint256 positionSeed, uint256 offsetSeed) external {
        (bool found, uint256 i) = _heldPosition(positionSeed);
        if (!found) return;
        uint256 held = ghostAdded[i] - ghostRemoved[i];
        int256 target = int256(held - expectedCommitment(i)) + int256(bound(offsetSeed, 0, 4)) - 2;
        if (target > 0 && uint256(target) <= held) _tryRemove(i, uint256(target));
    }

    /**
     * @notice Once time is within ten days of the unlock, land on the unlock second itself or one either side, so the
     * boundary is tested where it flips. Only from close by, so a run still spends most of its calls before the unlock.
     */
    function warpToTheUnlock(uint256 offsetSeed) external {
        uint256 target = uint256(unlockAt) + bound(offsetSeed, 0, 2) - 1;
        if (target > block.timestamp && target - block.timestamp <= 10 days) vm.warp(target);
    }

    /// @notice Move the price, so positions drift in and out of range and removals pay out in one currency or both.
    function swap(bool zeroForOne, uint256 amountSeed) external {
        if (manager.getLiquidity(id) == 0) return;
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(bound(amountSeed, 1e9, 1e19)),
                sqrtPriceLimitX96: zeroForOne ? TickMath.getSqrtPriceAtTick(-1800) : TickMath.getSqrtPriceAtTick(1800)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function warp(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 1, 10 days));
    }

    /// @notice The first position from the seed onward that still holds liquidity, so removals are rarely wasted.
    function _heldPosition(uint256 seed) private view returns (bool, uint256) {
        uint256 start = bound(seed, 0, positions.length - 1);
        for (uint256 k = 0; k < positions.length; k++) {
            uint256 i = (start + k) % positions.length;
            if (ghostAdded[i] > ghostRemoved[i]) return (true, i);
        }
        return (false, 0);
    }

    /// @notice Send the removal, having first worked out from this handler's record whether the floor allows it.
    function _tryRemove(uint256 i, uint256 amount) private {
        bool shouldPass = ghostAdded[i] - ghostRemoved[i] - amount >= expectedCommitment(i);
        Position memory p = positions[i];
        try p.router.modifyLiquidity(key, ModifyLiquidityParams(p.lower, p.upper, -int256(amount), p.salt), "") {
            ghostRemoved[i] += amount;
            removalsAllowed++;
            if (block.timestamp >= unlockAt) removalsAfterUnlock++;
            if (!shouldPass) breachedButAllowed++;
        } catch {
            removalsBlocked++;
            if (shouldPass) allowedButBlocked++;
        }
    }

    function _modify(uint256 i, int256 delta) private {
        Position memory p = positions[i];
        p.router.modifyLiquidity(key, ModifyLiquidityParams(p.lower, p.upper, delta, p.salt), "");
    }
}

contract LiquidityFloorHookInvariantTest is ForgeTest {
    using StateLibrary for IPoolManager;

    LiquidityFloorHook internal hook;
    LiquidityFloorHandler internal handler;
    PoolKey internal poolKey;
    PoolId internal poolId;

    uint16 internal constant FLOOR_BPS = 3_000;
    uint64 internal unlockAt;

    function setUp() public {
        setUpForge();

        hook = LiquidityFloorHook(
            deployHookTo(
                "src/hooks/LiquidityFloorHook.sol:LiquidityFloorHook",
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG,
                abi.encode(address(manager))
            )
        );

        unlockAt = uint64(block.timestamp + 90 days);
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        poolId = poolKey.toId();
        hook.configure(poolKey, LiquidityFloorHook.Config({floorBps: FLOOR_BPS, unlockTimestamp: unlockAt}));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        handler = new LiquidityFloorHandler(
            hook,
            manager,
            swapRouter,
            [new PoolModifyLiquidityTestNoChecks(manager), new PoolModifyLiquidityTestNoChecks(manager)],
            poolKey
        );
        targetContract(address(handler));
    }

    /// @notice The hook's ledger is exactly what was added and removed, position by position.
    function invariant_ledgerMatchesWhatWasAddedAndRemoved() public view {
        for (uint256 i = 0; i < handler.positionCount(); i++) {
            bytes32 position = handler.positionKeyOf(i);
            assertEq(hook.addedLiquidity(poolId, position), handler.ghostAdded(i), "added");
            assertEq(hook.removedLiquidity(poolId, position), handler.ghostRemoved(i), "removed");
        }
    }

    /// @notice The hook's view of each position agrees with the liquidity the PoolManager actually holds for it.
    function invariant_ledgerMatchesThePoolManager() public view {
        for (uint256 i = 0; i < handler.positionCount(); i++) {
            bytes32 position = handler.positionKeyOf(i);
            uint256 added = hook.addedLiquidity(poolId, position);
            uint256 removed = hook.removedLiquidity(poolId, position);
            assertLe(removed, added, "removed more than was added");
            assertEq(manager.getPositionLiquidity(poolId, position), added - removed, "ledger and pool disagree");
        }
    }

    /// @notice Before the unlock, the liquidity really left in every position is at least its floor.
    function invariant_theFloorHoldsInThePoolItself() public view {
        for (uint256 i = 0; i < handler.positionCount(); i++) {
            uint256 live = manager.getPositionLiquidity(poolId, handler.positionKeyOf(i));
            assertGe(live, handler.expectedCommitment(i), "a position fell below its commitment");
        }
    }

    /// @notice Committed plus withdrawable is exactly what is held, and nothing stays committed after the unlock.
    function invariant_withdrawablePlusCommittedIsHeld() public view {
        for (uint256 i = 0; i < handler.positionCount(); i++) {
            bytes32 position = handler.positionKeyOf(i);
            uint256 held = hook.addedLiquidity(poolId, position) - hook.removedLiquidity(poolId, position);
            uint256 committed = hook.committedLiquidity(poolId, position);
            assertEq(committed, handler.expectedCommitment(i), "commitment formula");
            assertEq(hook.withdrawableLiquidity(poolId, position) + committed, held, "free + committed != held");
            if (block.timestamp >= unlockAt) assertEq(committed, 0, "still committed after the unlock");
        }
    }

    /// @notice Every removal got exactly the verdict the floor implies: never blocked when allowed, never let through
    /// when it would breach.
    function invariant_removalVerdictsMatchTheFloor() public view {
        assertEq(handler.allowedButBlocked(), 0, "a permitted withdrawal was blocked");
        assertEq(handler.breachedButAllowed(), 0, "a withdrawal below the floor went through");
    }

    /// @notice Both sides of the floor were exercised, so the verdict check is not vacuous.
    function afterInvariant() public view {
        assertGt(handler.removalsAllowed(), 0, "no removal ever went through");
        assertGt(handler.removalsBlocked(), 0, "the floor never blocked anything");
    }
}
