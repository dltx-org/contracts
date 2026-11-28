// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {FailingPrecompile, HyperliquidLegUnwindTest} from "./HyperliquidLegUnwind.t.sol";
import {CoreState} from "./mocks/Mocks.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {HyperliquidLegState, HyperliquidModules} from "../src/HyperliquidLegState.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {Settings} from "../src/Types.sol";

/// The spot-balance precompile answering every token but one (USDH, 360), which reverts.
contract SelectiveSpot {
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;

    fallback(bytes calldata input) external returns (bytes memory) {
        (, uint64 t) = abi.decode(input, (address, uint64));
        if (t == 360) revert("token read down");
        (bool ok, bytes memory out) = CoreState(STATE).answer(address(this), input);
        if (!ok) revert("precompile error");
        return out;
    }
}

/*
 * The Hyperliquid leg when a HyperCore read fails for good or its account is not as this code reads it:
 * a pinned token's unreadable balance never holds the margin on HyperCore; a perp whose position can't
 * be read (a delisted one) holds none while DEX 0 shows no notional, so the margin still comes home and
 * the owner's narrower settings still apply; a reduction sent without HyperCore's clock is timed by the
 * unwind; the owner's Stop at a leg whose unwind ended is refused; every deposit sets the
 * standard account mode; a stranger's gift under 1 USDC neither moves nor holds the leg; a module that is
 * an EIP-7702 delegation is refused; the builder fee is gone.
 */
contract HyperliquidLegFailingReadsTest is HyperliquidLegUnwindTest {
    uint64 internal constant USDH = 360;

    function test_aTokenWhoseBalanceCannotBeReadNeverHoldsTheMarginOnHyperCore() public {
        _stop();
        _flatAndHome();
        core.setMargin(0, address(legH), 900e6, 0, 0);
        core.setWithdrawable(address(legH), 900e6);
        core.setSpot(address(legH), HYPE, RESERVE);
        vm.etch(HyperCore.PX_SPOT_BALANCE, type(SelectiveSpot).runtimeCode);
        uint256 n = _count();
        vm.roll(vm.getBlockNumber() + 25);
        _step();
        assertEq(_count(), n + 1, "the margin to spot");
        _assertToSpot(n, 900e6);
        assertFalse(u(legH).status().settled, "the unreadable token holds the end, never the money");
        // the key's sale of it is refused as nothing went
        vm.prank(STRANGER);
        vm.expectRevert(HyperCore.PrecompileFailed.selector);
        r(legH).sellResidue(3);
    }

    function test_anUnreadablePositionWithNoNotionalLetsTheMarginHome() public {
        _stop();
        _flatAndHome();
        core.setMargin(0, address(legH), 900e6, 0, 0); // no notional anywhere on DEX 0
        core.setWithdrawable(address(legH), 900e6);
        core.setSpot(address(legH), HYPE, RESERVE);
        vm.etch(HyperCore.PX_POSITION, type(FailingPrecompile).runtimeCode);
        uint256 n = _count();
        vm.roll(vm.getBlockNumber() + 25);
        _step();
        assertEq(_count(), n + 1, "the margin to spot");
        _assertToSpot(n, 900e6);
        // HyperCore applied it, and spot's USDC came to HyperEVM
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setWithdrawable(address(legH), 0);
        _usdcH().mint(address(legH), 900e6);
        vm.roll(vm.getBlockNumber() + 25);
        _step();
        assertEq(_sentHome(), 900e6, "home");
        assertTrue(u(legH).status().settled);
        assertTrue(u(legH).runAdmissible(), "no position: admissible");
        // with notional on DEX 0 an unreadable position is never none
        core.setMargin(0, address(legH), 900e6, 0, 1e6);
        assertFalse(u(legH).status().settled);
        assertFalse(u(legH).runAdmissible());
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, HyperCore.PX_POSITION));
        u(legH).holdings();
    }

    function test_unreadablePerpFactsLetOnlyNarrowerSettings() public {
        _running();
        vm.etch(HyperCore.PX_PERP_ASSET_INFO, type(FailingPrecompile).runtimeCode);
        (uint16 bound,,,,,,) = legH.limits();
        vm.prank(OWNER);
        vm.expectRevert(HyperliquidLegState.BadParams.selector);
        LegOwner(address(legH)).setSetting(Settings.HL_ORDER_BOUND, bytes32(uint256(bound) + 1));
        vm.prank(OWNER);
        LegOwner(address(legH)).setSetting(Settings.HL_ORDER_BOUND, bytes32(uint256(bound) - 1));
        (uint16 now_,,,,,,) = legH.limits();
        assertEq(now_, bound - 1);
    }

    function test_theUnwindTimesAReductionSentWithoutAClock() public {
        _running();
        core.setPosition(address(legH), uint16(PERP), -100);
        core.setL1Block(0);
        vm.prank(_key());
        r(legH).order(true, 10 * STEP, true, 0);
        core.setL1Block(2_000);
        _stopH();
        _flatAndHome();
        core.setL1Block(5_000);
        _step();
        _step();
        (bool revoked, bool unwinding) = _flags();
        assertTrue(revoked && !unwinding, "the unwind ended");
        core.setL1Block(1_000_000);
        assertTrue(u(legH).runAdmissible(), "the reduction timed, long past");
        (uint64 e,,,,,,) = legH.control();
        vm.prank(OWNER);
        LegOwner(address(legH)).recordRunByOwner(e + 1, GROUP);
    }

    function test_theOwnersStopAtALegWhoseUnwindEndedIsRefused() public {
        _stop();
        _flatAndHome();
        core.setL1Block(core.l1Block() + 1_000);
        _step();
        (bool revoked, bool unwinding) = _flags();
        assertTrue(revoked && !unwinding, "the unwind ended");
        (,,,,,, uint64 stops) = legH.control();
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(address(legH))).ownerStop();
        (,,,, bool again,, uint64 after_) = legH.control();
        assertFalse(again, "no unwind again");
        assertEq(after_, stops, "the count unmoved");
    }

    function test_everyDepositSetsTheStandardAccountMode() public {
        _running();
        _usdcH().mint(address(legH), 10e6);
        uint256 n = _count();
        vm.prank(_key());
        HyperliquidLegMargin(address(legH)).toMargin(10e6);
        assertEq(_count(), n + 1, "one action");
        (uint24 id, bytes memory body) = _action(n);
        assertEq(id, 16, "set abstraction");
        (address user, uint8 mode) = abi.decode(body, (address, uint8));
        assertEq(user, address(legH));
        assertEq(mode, 1, "disabled: the standard account");
    }

    function test_aGiftUnderOneUsdcNeitherMovesNorHoldsTheLeg() public {
        _stop();
        _flatAndHome();
        core.setL1Block(core.l1Block() + 1_000);
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 0.99e8); // a stranger's spot USDC
        _usdcH().mint(address(legH), 0.99e6); // and its HyperEVM USDC
        uint256 n = _count();
        _step();
        assertEq(_count(), n, "nothing sent to HyperEVM");
        assertEq(_sentHome(), 0, "nothing burnt home");
        (, bool unwinding) = _flags();
        assertFalse(unwinding, "settled with it");
        // at 1 USDC and above it moves as before
        _usdcH().mint(address(legH), 0.02e6);
        vm.prank(STRANGER);
        u(legH).sendHome();
        assertEq(_sentHome(), 1.01e6);
    }

    function test_aDelegatedModuleIsRefused() public {
        address eoa = address(0xDE1E6A7E);
        vm.etch(eoa, abi.encodePacked(hex"ef0100", address(legOwner)));
        HyperliquidModules memory m = hcModules(address(route), address(hcUnwind));
        (m.owner, m.ownerHash) = (eoa, eoa.codehash);
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLeg).creationCode, abi.encode(USDC_HYPEREVM, m)));
    }

    function test_theBuilderFeeIsGone() public {
        (bool ok, bytes memory ret) = address(legH).call(abi.encodeWithSignature("setBuilderFee(uint16)", uint16(1)));
        assertFalse(ok);
        assertEq(bytes4(ret), MemberState.Unsupported.selector);
        (ok, ret) = address(legH).call(abi.encodeWithSignature("builderFee()"));
        assertFalse(ok);
        assertEq(bytes4(ret), MemberState.Unsupported.selector);
    }

    /// The owner's residue exit is gone: the local exit replaces it at every leg type.
    function test_noResidueExitAtAHyperliquidLeg() public {
        _stop();
        vm.prank(OWNER);
        (bool ok, bytes memory ret) = address(legH).call(abi.encodeWithSignature("residueToOwner()"));
        assertFalse(ok);
        assertEq(bytes4(ret), MemberState.Unsupported.selector);
    }
}
