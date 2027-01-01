// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {yPot} from "src/yPot.sol";
import {YearnWrapper} from "src/YearnWrapper.sol";
import {yPotUma} from "src/yPotUma.sol";
import {UmaOptimisticOracleAdapter} from "src/UmaOptimisticOracleAdapter.sol";

import {MockUSDC} from "test/mocks/MockUSDC.sol";
import {MockERC4626Vault} from "test/mocks/MockERC4626Vault.sol";
import {MockUmaOptimisticOracle} from "test/mocks/MockUmaOptimisticOracle.sol";

interface IOracleSettle {
    function settle(address requester, bytes32 identifier, uint256 timestamp, bytes memory ancillaryData)
        external
        returns (uint256 payout);
}

/// @notice UMA appeals with UMA's fee switched on. `yPotUmaFork.t.sol` runs these same tests on UMA's real contracts.
contract yPotUmaConnectorTest is Test {
    bytes32 internal constant IDENTIFIER = "MULTIPLE_CHOICE_QUERY";
    // Quote, backslash and control characters: everything that could break out of a JSON string.
    string internal constant DESC = 'Will "A" win?\\","options":[["x","1"]]}\n\x01 done';

    IERC20 internal usdc;
    address internal umaOO;
    yPot internal pot;
    UmaOptimisticOracleAdapter internal adapter;
    yPotUma internal module;
    uint256 internal fee; // UMA's final fee, per side

    address internal treasury = makeAddr("treasury");
    address internal oracle0 = makeAddr("oracle0");
    address internal oracle1 = makeAddr("oracle1");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal reporter = makeAddr("reporter");
    address internal challenger = makeAddr("challenger");
    address internal appellant = makeAddr("appellant");

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        usdc = new MockUSDC();
        MockUmaOptimisticOracle mock = new MockUmaOptimisticOracle();
        mock.setFinalFee(250e6);
        mock.setRevertOnSettle(true); // no vote yet
        umaOO = address(mock);
        _deploy();
    }

    /// @dev UMA voters reach a decision.
    function _vote(uint256 id, int256 answer) internal virtual {
        MockUmaOptimisticOracle(umaOO).setRevertOnSettle(false);
        MockUmaOptimisticOracle(umaOO).setAnswer(module.ancillaryData(id), answer);
    }

    function _deploy() internal {
        address[] memory list = new address[](1);
        list[0] = address(this);
        YearnWrapper wrapper = new YearnWrapper(usdc, IERC4626(address(new MockERC4626Vault(usdc))), list);

        address[] memory oracles = new address[](2);
        (oracles[0], oracles[1]) = (oracle0, oracle1);
        pot = new yPot(address(usdc), address(wrapper), treasury, oracles);
        wrapper.setDepositor(address(pot), true);

        adapter = new UmaOptimisticOracleAdapter(umaOO, usdc, IDENTIFIER, new address[](0));
        module = new yPotUma(address(pot), address(adapter));
        pot.setUmaModule(address(module));
        adapter.setRequester(address(module), true);
        fee = adapter.escalationCost() / 2;

        address[5] memory users = [alice, bob, reporter, challenger, appellant];
        for (uint256 i; i < users.length; ++i) {
            deal(address(usdc), users[i], 10_000e6);
            vm.startPrank(users[i]);
            usdc.approve(address(pot), type(uint256).max);
            usdc.approve(address(module), type(uint256).max);
            vm.stopPrank();
        }
    }

    /// @dev Reported 1, challenged with 2, committee chose 2, then appealed.
    function _appealed() internal returns (uint256 id, uint256 bond, uint64 resTime) {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 14 days + 1);
        resTime = deadline + 2 hours;
        vm.prank(alice);
        id = pot.create(DESC, 'cid"', deadline, resTime, 3, "", address(0));
        vm.prank(alice);
        pot.bet(id, 1, 100e6, 0, type(uint256).max);
        vm.prank(bob);
        pot.bet(id, 2, 100e6, 0, type(uint256).max);

        vm.warp(uint256(deadline) + 1);
        pot.close(id);
        vm.warp(resTime);
        vm.prank(reporter);
        pot.report(id, 1);
        vm.prank(challenger);
        pot.challenge(id, 2);
        vm.prank(oracle0);
        pot.resolveDispute(id, 2);
        vm.prank(oracle1);
        pot.resolveDispute(id, 2);
        (,, bond,,,,,) = pot.getReport(id);

        vm.prank(appellant);
        module.startUmaAppeal(id);
        assertEq(usdc.balanceOf(address(module)), 2 * bond, "bonds wait in the module");
        assertEq(usdc.balanceOf(address(adapter)), 0, "the fee went to UMA");
    }

    function _has(address who) internal view returns (uint256) {
        return usdc.balanceOf(who) + pot.pendingWithdrawals(who);
    }

    function _state(uint256 id) internal view returns (uint8 winner, uint8 status) {
        (,,,,,,, winner, status,,) = pot.getMkt(id);
    }

    function _assertNothingStuck() internal view {
        assertEq(usdc.balanceOf(address(module)), 0, "module empty");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter empty");
    }

    function test_overturn_paysEveryone_and_costsAppellantOneFee() public {
        uint256 appellantBefore = _has(appellant);
        uint256 reporterBefore = _has(reporter);
        (uint256 id, uint256 bond,) = _appealed();
        vm.expectRevert();
        module.settleUmaAppeal(id); // no answer yet

        _vote(id, 1);
        module.settleUmaAppeal(id);

        (uint8 winner, uint8 status) = _state(id);
        assertEq(winner, 1);
        assertEq(status, 2);
        assertGt(fee, 0);
        assertEq(_has(appellant), appellantBefore - fee, "only UMA's own fee is spent");
        uint256 rake = bond * pot.disputeRakeBps() / 10_000;
        assertEq(_has(reporter), reporterBefore + bond - rake, "own bond plus the challenger's, minus the rake");
        _assertNothingStuck();

        vm.startPrank(reporter);
        pot.withdrawPending(); // the credits are backed by real money
        vm.stopPrank();
        vm.prank(appellant);
        pot.withdrawPending();
    }

    function test_affirm_sendsAppealBondToTreasury() public {
        uint256 appellantBefore = _has(appellant);
        uint256 challengerBefore = _has(challenger);
        (uint256 id, uint256 bond,) = _appealed();
        _vote(id, 2);
        module.settleUmaAppeal(id);

        (uint8 winner,) = _state(id);
        assertEq(winner, 2);
        assertEq(_has(appellant), appellantBefore - fee - module.calcUmaAppealBond(200e6));
        assertEq(_has(challenger), challengerBefore + bond - bond * pot.disputeRakeBps() / 10_000);
        _assertNothingStuck();
    }

    /// @dev UMIP-181: type(int256).max means "no answer possible".
    function test_unanswerable_cancels_and_refunds() public {
        uint256 appellantBefore = _has(appellant);
        uint256 reporterBefore = _has(reporter);
        uint256 challengerBefore = _has(challenger);
        (uint256 id,,) = _appealed();
        _vote(id, type(int256).max);
        module.settleUmaAppeal(id);

        (, uint8 status) = _state(id);
        assertEq(status, 4);
        assertEq(_has(appellant), appellantBefore - fee);
        assertEq(_has(reporter), reporterBefore);
        assertEq(_has(challenger), challengerBefore);
        _assertNothingStuck();
    }

    /// @dev Anyone can settle on UMA's oracle first. That must not block the appeal or lose the fee.
    function test_strangerSettlesOnUmaFirst() public {
        uint256 appellantBefore = _has(appellant);
        (uint256 id,, uint64 resTime) = _appealed();
        _vote(id, 1);
        uint256 payout = IOracleSettle(umaOO).settle(address(adapter), IDENTIFIER, resTime, module.ancillaryData(id));
        assertEq(payout, fee, "UMA returns a payout here, not the answer");

        module.settleUmaAppeal(id);
        (uint8 winner,) = _state(id);
        assertEq(winner, 1);
        assertEq(_has(appellant), appellantBefore - fee);
        _assertNothingStuck();
    }

    function test_expire_refundsBonds_and_lateFeeCanBeReclaimed() public {
        uint256 appellantBefore = _has(appellant);
        uint256 reporterBefore = _has(reporter);
        uint256 challengerBefore = _has(challenger);
        (uint256 id,,) = _appealed();
        vm.warp(vm.getBlockTimestamp() + 30 days + 1);
        module.expireUmaAppeal(id);

        (uint8 winner, uint8 status) = _state(id);
        assertEq(winner, 2);
        assertEq(status, 2);
        assertEq(_has(reporter), reporterBefore, "reporter bond back");
        assertEq(_has(challenger), challengerBefore, "challenger bond back");
        assertEq(_has(appellant), appellantBefore - 2 * fee, "fee still at UMA");

        vm.expectRevert();
        module.reclaimUmaFee(id); // still no answer

        _vote(id, 1);
        module.reclaimUmaFee(id);
        assertEq(_has(appellant), appellantBefore - fee);
        (winner,) = _state(id);
        assertEq(winner, 2, "a late answer changes nothing");
        _assertNothingStuck();

        vm.expectRevert(yPotUma.E2.selector);
        module.reclaimUmaFee(id);
    }

    function test_reclaim_onlyAfterExpiry() public {
        (uint256 id,,) = _appealed();
        vm.expectRevert(yPotUma.E2.selector);
        module.reclaimUmaFee(id);
        _vote(id, 1);
        module.settleUmaAppeal(id);
        vm.expectRevert(yPotUma.E2.selector);
        module.reclaimUmaFee(id);
    }

    function test_question_isValidJson_despiteHostileText() public {
        (uint256 id,,) = _appealed();
        string memory q = string(module.ancillaryData(id));
        assertLt(bytes(q).length, 8139, "UMA's size limit");

        string[] memory keys = vm.parseJsonKeys(q, "$");
        assertEq(keys.length, 3, "title, description, options");
        string memory start = 'Will "A" win?\\","options":[["x","1"]]}   done --- ';
        bytes memory d = bytes(vm.parseJsonString(q, ".description"));
        for (uint256 i; i < bytes(start).length; ++i) {
            assertEq(d[i], bytes(start)[i], "text survives unchanged");
        }
        for (uint256 i; i < 3; ++i) {
            string[] memory option = vm.parseJsonStringArray(q, string.concat(".options[", vm.toString(i), "]"));
            assertEq(option.length, 2);
            assertEq(option[0], string.concat("Outcome ", vm.toString(i + 1)));
            assertEq(option[1], vm.toString(i + 1));
        }
        assertFalse(vm.keyExistsJson(q, ".options[3]"));
    }

    /// @dev The longest text yPot allows, all of it needing escapes, still fits UMA's limit.
    function test_question_longestText_fits() public {
        bytes memory text = new bytes(1024);
        bytes memory cid = new bytes(128);
        for (uint256 i; i < 1024; ++i) {
            text[i] = '"';
            if (i < 128) cid[i] = '"';
        }
        uint64 deadline = uint64(vm.getBlockTimestamp() + 14 days);
        vm.prank(alice);
        uint256 id = pot.create(string(text), string(cid), deadline, deadline + 2 hours, 5, "", address(0));
        vm.mockCall(
            address(pot),
            abi.encodeCall(pot.getReport, (id)),
            abi.encode(reporter, uint8(1), 1, uint64(1), uint16(1), challenger, uint8(2), 1)
        );
        assertLt(module.ancillaryData(id).length, 8139);
    }

    function test_adapter_rejectsStrangersAndReuse() public {
        vm.expectRevert(UmaOptimisticOracleAdapter.Unauthorized.selector);
        adapter.escalate(1, "q", 1);

        (uint256 id,, uint64 resTime) = _appealed();
        bytes memory q = module.ancillaryData(id);
        _vote(id, 1);
        vm.expectRevert(UmaOptimisticOracleAdapter.Unauthorized.selector);
        adapter.settle(resTime, q);

        vm.startPrank(address(module));
        vm.expectRevert(UmaOptimisticOracleAdapter.RequestSlotUsed.selector);
        adapter.escalate(resTime, q, 1);
        adapter.settle(resTime, q);
        vm.expectRevert(UmaOptimisticOracleAdapter.AlreadySettled.selector);
        adapter.settle(resTime, q);
        vm.stopPrank();
    }

    function test_adapter_refusesAddressThatIsNotAnOracle() public {
        vm.expectRevert();
        new UmaOptimisticOracleAdapter(address(usdc), usdc, IDENTIFIER, new address[](0));
    }
}
