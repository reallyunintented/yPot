// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {yPot} from "src/yPot.sol";
import {MockUSDC} from "test/mocks/MockUSDC.sol";
import {MockVault} from "test/mocks/MockVault.sol";

contract yPotResolutionGuardsTest is Test {
    uint8 private constant ST_RESOLVED = 2;
    uint8 private constant ST_CANCELLED = 4;
    uint8 private constant ST_REPORTED = 5;
    uint8 private constant ST_APPEALABLE = 7;

    MockUSDC internal usdc;
    yPot internal pot;
    address internal winner = address(0xA11CE);
    address internal loser = address(0xB0B);
    address internal reporter = address(0x3333);
    address internal second = address(0x4444);

    function _deploy(uint256 oracleCount) internal {
        vm.warp(1_700_000_000);
        usdc = new MockUSDC();
        address[] memory o = new address[](oracleCount);
        for (uint256 i; i < oracleCount; ++i) {
            o[i] = _oracle(i);
        }
        pot = new yPot(address(usdc), address(new MockVault(address(usdc))), address(0xBEEF), o);
        address[5] memory who = [address(this), winner, loser, reporter, second];
        for (uint256 i; i < who.length; ++i) {
            usdc.mint(who[i], 1_000_000e6);
            vm.prank(who[i]);
            usdc.approve(address(pot), type(uint256).max);
        }
    }

    function _oracle(uint256 i) internal pure returns (address) {
        return address(uint160(0x1000 + i));
    }

    /// @dev Winner and loser bet 400 each; outcome 1 is reported.
    function _reported() internal returns (uint256 id, uint256 t) {
        uint64 dl = uint64(vm.getBlockTimestamp() + 15 days);
        id = pot.create("m", "", dl, dl + 1 hours, 3, "", address(0));
        vm.prank(winner);
        pot.bet(id, 1, 400e6, 0, type(uint256).max);
        vm.prank(loser);
        pot.bet(id, 2, 400e6, 0, type(uint256).max);
        t = uint256(dl) + 1 hours;
        vm.warp(t);
        pot.close(id);
        vm.prank(reporter);
        pot.report(id, 1);
    }

    function _status(uint256 id) internal view returns (uint8 s) {
        (,,,,,,,, s,,) = pot.getMkt(id);
    }

    function _expireReverts(uint256 id) internal {
        vm.expectRevert(yPot.E2.selector);
        pot.expireUnconfirmedReport(id);
    }

    // --- Pause ---------------------------------------------------------------

    function test_winner_gets_full_confirm_time_after_pause() public {
        _deploy(3);
        (uint256 id, uint256 t) = _reported();
        vm.warp(t + 90 hours);
        pot.pause();

        vm.warp(t + 200 hours);
        _expireReverts(id);
        pot.unpause();
        vm.warp(t + 248 hours);
        _expireReverts(id);

        vm.prank(winner);
        pot.confirmReport(id, 200e6, 0, type(uint256).max);
        pot.acceptReport(id);
        assertEq(_status(id), ST_RESOLVED);
    }

    function test_unconfirmed_report_still_expires_after_pause() public {
        _deploy(3);
        (uint256 id, uint256 t) = _reported();
        vm.warp(t + 90 hours);
        pot.pause();
        vm.warp(t + 200 hours);
        pot.unpause();
        vm.warp(t + 248 hours + 1);
        pot.expireUnconfirmedReport(id);
        assertEq(_status(id), ST_CANCELLED);
    }

    function test_short_early_pause_does_not_delay_expiry() public {
        _deploy(3);
        (uint256 id, uint256 t) = _reported();
        pot.pause();
        vm.warp(t + 1 hours);
        pot.unpause();
        vm.warp(t + 96 hours);
        _expireReverts(id);
        vm.warp(t + 96 hours + 1);
        pot.expireUnconfirmedReport(id);
        assertEq(_status(id), ST_CANCELLED);
    }

    function test_pause_cannot_block_expiry_beyond_thirty_days() public {
        _deploy(3);
        (uint256 id, uint256 t) = _reported();
        uint256 latest = t + 96 hours + 30 days;

        // Unpausing right before the limit does not extend it.
        vm.warp(latest - 1 hours);
        pot.pause();
        pot.unpause();
        vm.warp(latest);
        _expireReverts(id);

        // Neither does an abandoned pause.
        pot.pause();
        vm.warp(latest + 1);
        pot.expireUnconfirmedReport(id);
        assertEq(_status(id), ST_CANCELLED);
        vm.prank(loser);
        pot.emergencyWithdraw(id, 0);
        assertEq(usdc.balanceOf(loser), 1_000_000e6);
    }

    // --- Oracle majority -----------------------------------------------------

    function test_deploy_requires_strict_majority_for_every_committee_size() public {
        for (uint256 n = 2; n <= 9; ++n) {
            _deploy(n);
            assertEq(pot.confirms(), n / 2 + 1);
        }
    }

    function test_five_of_nine_oracles_needed() public {
        _deploy(9);
        (uint256 id,) = _reported();
        vm.prank(second);
        pot.challenge(id, 2);
        for (uint256 i; i < 5; ++i) {
            assertEq(_status(id), ST_REPORTED);
            vm.prank(_oracle(i));
            pot.resolveDispute(id, 2);
        }
        assertEq(_status(id), ST_APPEALABLE);
    }

    function test_adding_oracle_cannot_break_majority() public {
        _deploy(3);
        vm.expectRevert(yPot.E1.selector);
        pot.setOracle(_oracle(3), true);

        pot.setConfirms(3);
        pot.setOracle(_oracle(3), true);
        assertEq(pot.oracleN(), 4);
        pot.setOracle(_oracle(3), true); // already active: no change
        assertEq(pot.oracleN(), 4);
    }

    // --- Fake disputes -------------------------------------------------------

    /// @dev One person reports and challenges with two addresses, paying nothing else.
    function testFuzz_disputing_yourself_never_pays(uint256 fee) public {
        fee = bound(fee, 0, 1000e6);
        _deploy(3);
        pot.setFee(fee);
        uint256 start = usdc.balanceOf(reporter) + usdc.balanceOf(second);
        (uint256 id, uint256 t) = _reported();
        vm.prank(second);
        pot.challenge(id, 2);
        vm.prank(_oracle(0));
        pot.resolveDispute(id, 1);
        vm.prank(_oracle(1));
        pot.resolveDispute(id, 1);
        vm.warp(t + 72 hours + 1);
        pot.finalize(id);
        vm.prank(reporter);
        pot.withdrawPending();
        assertLe(usdc.balanceOf(reporter) + usdc.balanceOf(second), start);
    }

    function test_bounty_is_capped_and_fee_fully_allocated() public {
        _deploy(3);
        pot.setFee(1000e6);
        (uint256 id, uint256 t) = _reported();
        assertEq(pot.pendingWithdrawals(address(0xBEEF)) + pot.reserveAssets(), 995e6);

        vm.prank(winner);
        pot.confirmReport(id, 200e6, 0, type(uint256).max);
        vm.warp(t + 48 hours + 1);
        pot.acceptReport(id);
        vm.warp(t + 73 hours);
        pot.finalize(id);
        assertEq(pot.pendingWithdrawals(reporter), 105e6, "100 bond + 5 bounty");
    }
}
