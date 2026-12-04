// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";

import {FadeDeployer} from "../src/FadeDeployer.sol";
import {FadeHook} from "../src/FadeHook.sol";
import {FadeBase} from "./FadeBase.sol";

// price words, updates, access, deployment
contract FadeHookTest is FadeBase {
    uint256 private constant DATA_MASK = (uint256(1) << 224) - 1;

    function _tokenIsCurrency0() internal pure override returns (bool) {
        return true;
    }

    function test_update_writesDataAndTimestamp() public {
        vm.warp(vm.getBlockTimestamp() + 7);
        assertTrue(_update(UPDATER1, abi.encodePacked(uint8(3), bytes32(type(uint256).max))));
        uint256 word = hook.getWord(UPDATER1, 3);
        assertEq(word & DATA_MASK, DATA_MASK, "data");
        assertEq(word >> 224, vm.getBlockTimestamp(), "timestamp is set by the contract");
        // _banks is the mapping in slot 0: bank = keccak(writer, 0), then + word index
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(UPDATER1, uint256(0)))) + 3);
        assertEq(uint256(vm.load(address(hook), slot)), word, "slot = bank of the writer + index");
    }

    function test_update_severalWordsInOneCall() public {
        bytes memory payload = abi.encodePacked(
            uint8(0), bytes32(uint256(11)), uint8(7), bytes32(uint256(22)), uint8(255), bytes32(uint256(33))
        );
        assertTrue(_update(UPDATER0, payload));
        assertEq(hook.getWord(UPDATER0, 0) & DATA_MASK, 11);
        assertEq(hook.getWord(UPDATER0, 7) & DATA_MASK, 22);
        assertEq(hook.getWord(UPDATER0, 255) & DATA_MASK, 33);
        assertEq(hook.getWord(UPDATER0, 0) >> 224, vm.getBlockTimestamp(), "heartbeat");
    }

    // anyone can write, but only into their own bank
    function test_update_strangerWritesOnlyItsOwnBank() public {
        uint24 sellFee = hook.getFee(sellKey, false);
        uint24 buyFee = hook.getFee(buyKey, true);
        // mid 8 % below base, no spread: we'd sell cheap if this counted
        assertTrue(_update(STRANGER, abi.encodePacked(uint8(0), bytes32(_word0(-8000, 0)))));
        assertEq(hook.getWord(STRANGER, 0) & DATA_MASK, _word0(-8000, 0));
        assertEq(hook.getWord(UPDATER0, 0) & DATA_MASK, _word0(0, 39));
        assertEq(hook.getFee(sellKey, false), sellFee);
        assertEq(hook.getFee(buyKey, true), buyFee);
    }

    // whatever a stranger writes: quote, fees and our words don't change
    function testFuzz_update_strangerChangesNothing(address stranger, uint8 i0, bytes32 w0, uint8 i1, bytes32 w1)
        public
    {
        vm.assume(stranger != UPDATER0);
        assumeNotForgeAddress(stranger);
        (, uint256 bid, uint256 ask, bool live) = hook.targets(c0, c1);
        uint24[4] memory fees = [
            hook.getFee(sellKey, true),
            hook.getFee(sellKey, false),
            hook.getFee(buyKey, true),
            hook.getFee(buyKey, false)
        ];
        uint256 heartbeat = hook.getWord(UPDATER0, 0);
        uint256 ours0 = hook.getWord(UPDATER0, i0);
        uint256 ours1 = hook.getWord(UPDATER0, i1);

        assertTrue(_update(stranger, abi.encodePacked(i0, w0, i1, w1)));
        assertEq(hook.getWord(stranger, i1) & DATA_MASK, uint256(w1) & DATA_MASK, "written, into its own bank");

        (, uint256 bidAfter, uint256 askAfter, bool liveAfter) = hook.targets(c0, c1);
        assertEq(bidAfter, bid);
        assertEq(askAfter, ask);
        assertEq(liveAfter, live);
        assertEq(hook.getFee(sellKey, true), fees[0]);
        assertEq(hook.getFee(sellKey, false), fees[1]);
        assertEq(hook.getFee(buyKey, true), fees[2]);
        assertEq(hook.getFee(buyKey, false), fees[3]);
        assertEq(hook.getWord(UPDATER0, 0), heartbeat);
        assertEq(hook.getWord(UPDATER0, i0), ours0);
        assertEq(hook.getWord(UPDATER0, i1), ours1);
    }

    function test_update_rejectsMalformedLength() public {
        assertFalse(_update(UPDATER0, abi.encodePacked(bytes32(uint256(1)))));
        assertFalse(_update(UPDATER0, abi.encodePacked(uint8(0), bytes32(uint256(1)), uint8(1))));
    }

    // write every index of two banks, nothing else may change
    function test_update_reachesOnlyTheWritersBank() public {
        bytes32[7] memory before;
        for (uint256 i; i < 7; ++i) {
            before[i] = vm.load(address(hook), bytes32(i));
        }
        assertEq(address(uint160(uint256(before[1]))), OWNER, "owner in slot 1");
        FadeHook.Feed memory feedBefore = hook.getFeed(c0, c1);

        bytes memory payload;
        for (uint256 i; i < 256; ++i) {
            payload = abi.encodePacked(payload, uint8(i), bytes32(type(uint256).max));
        }
        assertTrue(_update(UPDATER0, payload));
        assertTrue(_update(STRANGER, payload));

        for (uint256 i; i < 7; ++i) {
            assertEq(vm.load(address(hook), bytes32(i)), before[i]);
        }
        assertEq(hook.owner(), OWNER);
        assertEq(hook.getFeed(c0, c1).sqrtBaseX96, feedBefore.sqrtBaseX96);
        assertTrue(hook.liquidityManagers(address(liq)));
    }

    // an update with the top 32 bits zero starts with index, 0, 0, 0
    // no hook function may have a selector like that, or the update would hit it
    function test_update_cannotHitAFunctionSelector() public view {
        bytes4[23] memory selectors = [
            hook.rebase.selector,
            hook.beforeInitialize.selector,
            hook.beforeAddLiquidity.selector,
            hook.beforeSwap.selector,
            hook.getFee.selector,
            hook.targets.selector,
            hook.setParams.selector,
            hook.setFeed.selector,
            hook.setLiquidityManager.selector,
            hook.transferOwnership.selector,
            hook.acceptOwnership.selector,
            hook.pairKey.selector,
            hook.getWord.selector,
            hook.getFeed.selector,
            hook.callerFee.selector,
            hook.setCallerFee.selector,
            hook.getHookPermissions.selector,
            hook.owner.selector,
            hook.pendingOwner.selector,
            hook.params.selector,
            hook.liquidityManagers.selector,
            hook.poolManager.selector,
            hook.MAX_FEE.selector
        ];
        for (uint256 i; i < selectors.length; ++i) {
            assertTrue(uint32(selectors[i]) & 0x00ffffff != 0, "selector collides with an update");
        }
    }

    // gas of the full update tx (incl. 21k base + calldata)
    function test_update_gas() public {
        // words 1 and 2 are non-zero in steady state
        _update(UPDATER0, abi.encodePacked(uint8(1), bytes32(uint256(1)), uint8(2), bytes32(uint256(1))));

        assertTrue(_update(UPDATER0, abi.encodePacked(uint8(0), bytes32(_word0(5, 39)))));
        uint256 one = vm.lastFrameGas().gasTotalUsed;
        assertTrue(
            _update(
                UPDATER0,
                abi.encodePacked(
                    uint8(0),
                    bytes32(_word0(6, 39)),
                    uint8(1),
                    bytes32(uint256(123456)),
                    uint8(2),
                    bytes32(uint256(654321))
                )
            )
        );
        uint256 three = vm.lastFrameGas().gasTotalUsed;
        emit log_named_uint("update, 1 word, transaction gas", one);
        emit log_named_uint("update, 3 words, transaction gas", three);
        assertLt(one, 27_500);
        assertLt(three, 38_500);
    }

    function test_rebase_movesBaseAndWordTogether() public {
        (, uint256 bid0, uint256 ask0,) = hook.targets(c0, c1);
        // new base 1 % higher (sqrt: 0.5 %), index back to the middle -> quote moves 1 %
        uint160 newBase = uint160(uint256(sqrtBase) * 1_004_987_562 / 1_000_000_000);
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = hook.pairKey(c0, c1);
        uint160[] memory bases = new uint160[](1);
        bases[0] = newBase;
        vm.prank(UPDATER0);
        hook.rebase(keys, bases, abi.encodePacked(uint8(0), bytes32(_word0(0, 39))));

        (uint160 base, uint256 bid1, uint256 ask1, bool live) = hook.targets(c0, c1);
        assertEq(base, newBase);
        assertTrue(live);
        // multiples of the base are unchanged, the base itself moved
        assertEq(bid1, bid0);
        assertEq(ask1, ask0);
    }

    function test_rebase_onlyEnabledUpdater() public {
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = hook.pairKey(c0, c1);
        uint160[] memory bases = new uint160[](1);
        bases[0] = sqrtBase;
        vm.prank(STRANGER);
        vm.expectRevert(FadeHook.NotUpdater.selector);
        hook.rebase(keys, bases, "");

        vm.prank(OWNER);
        hook.setParams(0, 200_000, 5, UPDATER1); // updater 1 takes over
        vm.prank(UPDATER0);
        vm.expectRevert(FadeHook.NotUpdater.selector);
        hook.rebase(keys, bases, "");

        keys[0] = bytes32(uint256(1));
        vm.prank(UPDATER1);
        vm.expectRevert(FadeHook.BadFeed.selector);
        hook.rebase(keys, bases, "");
    }

    function test_initialize_onlyOwnerOrManager() public {
        PoolKey memory key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 5, IHooks(address(hook)));
        vm.prank(STRANGER);
        vm.expectRevert();
        manager.initialize(key, sqrtBase);

        vm.prank(OWNER);
        manager.initialize(key, sqrtBase);
    }

    // with a static fee the PoolManager ignores the hook's fee, so those pools are refused
    function test_initialize_refusesStaticFee() public {
        PoolKey memory key = PoolKey(c0, c1, 3000, 60, IHooks(address(hook)));
        vm.prank(OWNER);
        vm.expectRevert();
        manager.initialize(key, sqrtBase);
    }

    function test_addLiquidity_onlyManager() public {
        vm.prank(STRANGER);
        vm.expectRevert();
        router.modifyLiquidity(sellKey, ModifyLiquidityParams(sellLower - 10, sellLower - 9, 1e12, 0));
    }

    function test_callbacks_onlyPoolManager() public {
        vm.expectRevert(FadeHook.NotPoolManager.selector);
        hook.beforeInitialize(OWNER, sellKey, sqrtBase);
        vm.expectRevert(FadeHook.NotPoolManager.selector);
        hook.beforeAddLiquidity(address(liq), sellKey, ModifyLiquidityParams(0, 1, 1, 0), "");
    }

    function test_config_onlyOwner() public {
        vm.startPrank(STRANGER);
        vm.expectRevert(FadeHook.NotOwner.selector);
        hook.setParams(0, 0, 0, UPDATER1);
        vm.expectRevert(FadeHook.NotOwner.selector);
        hook.setFeed(c0, c1, _feed(sqrtBase));
        vm.expectRevert(FadeHook.NotOwner.selector);
        hook.setLiquidityManager(STRANGER, true);
        vm.expectRevert(FadeHook.NotOwner.selector);
        hook.transferOwnership(STRANGER);
        vm.stopPrank();

        vm.startPrank(OWNER);
        vm.expectRevert(FadeHook.BadParams.selector);
        hook.setParams(200_001, 0, 0, UPDATER1);
        vm.expectRevert(FadeHook.BadParams.selector);
        hook.setParams(0, 200_001, 0, UPDATER1);
        FadeHook.Feed memory bad = _feed(sqrtBase);
        bad.shift = 201;
        vm.expectRevert(FadeHook.BadFeed.selector);
        hook.setFeed(c0, c1, bad);
        hook.transferOwnership(STRANGER);
        vm.stopPrank();
        vm.prank(STRANGER);
        hook.acceptOwnership();
        assertEq(hook.owner(), STRANGER);
    }

    // updater = address(0) turns quoting off: max fee, not live
    function test_updaterZero_switchesQuotingOff() public {
        assertLt(hook.getFee(sellKey, false), hook.MAX_FEE());
        vm.warp(vm.getBlockTimestamp() + 3);
        vm.prank(OWNER);
        hook.setParams(0, 200_000, 5, address(0));
        assertEq(hook.getFee(sellKey, false), hook.MAX_FEE());
        assertEq(hook.getFee(buyKey, true), hook.MAX_FEE());
        (,,, bool live) = hook.targets(c0, c1);
        assertFalse(live);
    }

    function test_setCallerFee_onlyOwnerAndCapped() public {
        uint24 max = hook.MAX_FEE();
        vm.prank(STRANGER);
        vm.expectRevert(FadeHook.NotOwner.selector);
        hook.setCallerFee(STRANGER, 1);

        vm.startPrank(OWNER);
        vm.expectRevert(FadeHook.BadParams.selector);
        hook.setCallerFee(STRANGER, max + 1);
        vm.expectEmit(address(hook));
        emit FadeHook.CallerFeeSet(STRANGER, max);
        hook.setCallerFee(STRANGER, max);
        assertEq(hook.callerFee(STRANGER), max);
        hook.setCallerFee(STRANGER, 0);
        vm.stopPrank();
        assertEq(hook.callerFee(STRANGER), 0);
    }

    // address FadeDeployer gives the hook for a salt
    function _create2(address deployer, bytes32 salt, bytes32 initHash) private pure returns (address a) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore8(p, 0xff)
            mstore(add(p, 0x01), shl(96, deployer))
            mstore(add(p, 0x15), salt)
            mstore(add(p, 0x35), initHash)
            a := and(keccak256(p, 0x55), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }

    // same deployer + salt = same address, whatever the params
    function test_deployer_addressIgnoresParameters() public {
        FadeDeployer deployer = new FadeDeployer();
        bytes32 initHash = keccak256(type(FadeHook).creationCode);
        bytes32 salt;
        address predicted;
        for (uint256 i;; ++i) {
            salt = bytes32((uint256(uint160(address(this))) << 96) | i);
            predicted = _create2(address(deployer), salt, initHash);
            if (uint160(predicted) & 0x3fff == HOOK_FLAGS) break;
        }
        assertEq(deployer.computeAddress(salt), predicted);

        // somebody else cannot use the salt
        vm.prank(STRANGER);
        vm.expectRevert(FadeDeployer.SaltNotOwned.selector);
        deployer.deploy(salt, manager, STRANGER);

        // params that would burn the address are refused
        vm.expectRevert(FadeDeployer.BadParameters.selector);
        deployer.deploy(salt, manager, address(0));
        vm.expectRevert(FadeDeployer.BadParameters.selector);
        deployer.deploy(salt, IPoolManager(address(0xdead)), OWNER);

        uint256 snapshot = vm.snapshotState();
        FadeHook a = deployer.deploy(salt, manager, OWNER);
        assertEq(address(a), predicted);
        assertEq(address(a.poolManager()), address(manager));
        assertEq(a.owner(), OWNER);
        (,,, address updater,) = a.params();
        assertEq(updater, address(0), "no updater until the owner sets one");

        vm.revertToState(snapshot);
        FadeHook b = deployer.deploy(salt, IPoolManager(address(router)), STRANGER);
        assertEq(address(b), predicted, "address must not depend on the parameters");
        assertEq(b.owner(), STRANGER);
    }
}
