// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

import {YPotLib} from "./yPotLib.sol";

interface IUmaOptimisticOracleAdapter {
    function escalationCost() external view returns (uint256);
    function escalate(uint256 ts, bytes memory ancillary, int256 proposedPrice) external;
    function settle(uint256 ts, bytes memory ancillary) external returns (int256 price, uint256 refund);
}

interface IyPotUmaTarget {
    function asset() external view returns (IERC20);
    function treasury() external view returns (address);
    function disputeRakeBps() external view returns (uint256);

    // Smaller focused views (avoid stack-too-deep)
    function getMkt(uint256 id)
        external
        view
        returns (
            string memory desc,
            string memory cid,
            uint64 created,
            uint64 deadline,
            uint64 resTime,
            uint64 resolved,
            uint8 outcomes,
            uint8 winner,
            uint8 status,
            address creator,
            uint256 prin
        );

    function getAppealInfo(uint256 id)
        external
        view
        returns (uint64 appealDeadline, uint64 umaStartedAt, address umaAppellant, uint256 umaAppealBond);

    function getDisputeMode(uint256 id) external view returns (uint8);

    function getReport(uint256 id)
        external
        view
        returns (
            address reporter,
            uint8 outcome,
            uint256 bond,
            uint64 reportedAt,
            uint16 confirmBpsSnapshot,
            address challenger,
            uint8 challengeOutcome,
            uint256 challengeBond
        );

    function umaBeginAppeal(uint256 id, address appellant, uint256 appealBond)
        external
        returns (uint256 rb, uint256 cb, uint64 resTime, uint8 committeeWinner);

    function umaConsumeAppealBond(uint256 id) external returns (address appellant, uint256 bond);
    function umaCreditPending(address recipient, uint256 amount) external;
    function umaResolve(uint256 id, uint8 winner) external;
    function umaCancel(uint256 id) external;
}

/**
 * @title yPotUma
 * @notice External UMA appeal module for yPot.
 * @dev Handles UMA dispute lifecycle without using delegatecall.
 *
 * The reporter and challenger bonds wait in this contract during the vote and never go to UMA, so they are
 * always available when the appeal ends, even if UMA does not answer. The appellant pays UMA's fee.
 */
contract yPotUma is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint8 private constant ST_APPEALABLE = 7;
    uint8 private constant ST_UMA_PENDING = 8;
    uint8 private constant DISPUTE_UMA = 1;

    uint256 private constant BPS = 10_000;
    uint256 private constant UMA_APPEAL_BOND_BPS = 500;
    uint256 private constant MIN_UMA_APPEAL_BOND = 50e6;
    uint256 private constant UMA_STALE_TIMEOUT = 30 days;

    error E2(); // InvalidState

    IyPotUmaTarget public immutable pot;
    IERC20 public immutable asset;
    IUmaOptimisticOracleAdapter public immutable umaOracle;

    event UmaAppealStarted(uint256 indexed id, address indexed appellant);
    event UmaDisputeSettled(uint256 indexed id, int256 resolvedPrice);
    event UmaDisputeExpired(uint256 indexed id);
    event UmaFeeReclaimed(uint256 indexed id, address indexed appellant, uint256 amount);
    event DisputeRaked(uint256 indexed id, address indexed loser, uint256 rake);

    struct UmaSettlementContext {
        bytes ancillary;
        uint64 resTime;
        uint8 outcomes;
        uint8 committeeWinner;
        uint8 reportedOutcome;
        uint8 challengedOutcome;
        address reporter;
        address challenger;
        uint256 reportBond;
        uint256 challengeBond;
    }

    struct EscrowedBonds {
        uint256 reportBond;
        uint256 challengeBond;
    }

    struct UmaStartContext {
        uint64 resTime;
        uint8 outcomes;
        uint8 committeeWinner;
        uint8 reportedOutcome;
        uint8 challengedOutcome;
        uint256 principal;
        uint256 reportBond;
        uint256 challengeBond;
    }

    struct UmaReportContext {
        uint8 reportedOutcome;
        uint8 challengedOutcome;
        uint256 reportBond;
        uint256 challengeBond;
        address reporter;
        address challenger;
    }

    mapping(uint256 => EscrowedBonds) private _escrowedBonds;

    /// @notice Who gets UMA's returned fee for an appeal that expired before UMA answered.
    mapping(uint256 => address) public lateFeeOwner;

    /// @notice Deploys the UMA appeal module for a given yPot and oracle adapter.
    /// @param pot_ Address of the yPot contract.
    /// @param umaOracle_ Address of the UMA optimistic oracle adapter.
    constructor(address pot_, address umaOracle_) {
        pot = IyPotUmaTarget(pot_);
        asset = pot.asset();
        umaOracle = IUmaOptimisticOracleAdapter(umaOracle_);
        asset.forceApprove(umaOracle_, type(uint256).max);
    }

    /// @notice Computes the UMA appeal bond for a given market principal.
    /// @param prin Total principal deposited in the market.
    /// @return Appeal bond amount in asset units.
    function calcUmaAppealBond(uint256 prin) public pure returns (uint256) {
        return YPotLib.calcBond(prin, UMA_APPEAL_BOND_BPS, MIN_UMA_APPEAL_BOND);
    }

    /// @notice Starts a UMA appeal for a market in the appealable state.
    /// @dev Caller must have approved `asset` for the appeal bond plus `umaOracle.escalationCost()`.
    ///      Half of that cost is UMA's fee, the other half comes back to the appellant when UMA answers.
    /// @param id Market identifier.
    function startUmaAppeal(uint256 id) external nonReentrant {
        UmaStartContext memory ctx = _loadStartContext(id);

        uint256 appealBond = calcUmaAppealBond(ctx.principal);
        asset.safeTransferFrom(msg.sender, address(pot), appealBond);

        (uint256 escrowRb, uint256 escrowCb, uint64 ts, uint8 proposed) = pot.umaBeginAppeal(id, msg.sender, appealBond);
        if (
            escrowRb != ctx.reportBond || escrowCb != ctx.challengeBond || ts != ctx.resTime
                || proposed != ctx.committeeWinner
        ) revert E2();
        _escrowedBonds[id] = EscrowedBonds({reportBond: escrowRb, challengeBond: escrowCb});
        asset.safeTransferFrom(address(pot), address(this), escrowRb + escrowCb);

        asset.safeTransferFrom(msg.sender, address(this), umaOracle.escalationCost());
        umaOracle.escalate(uint256(ctx.resTime), ancillaryData(id), int256(uint256(ctx.committeeWinner)));

        emit UmaAppealStarted(id, msg.sender);
    }

    /// @notice Settles a pending UMA appeal after the oracle has resolved.
    /// @dev Distributes bonds based on the UMA outcome. Invalid prices trigger cancellation.
    /// @param id Market identifier.
    function settleUmaAppeal(uint256 id) external nonReentrant {
        UmaSettlementContext memory ctx = _loadPendingUmaContext(id);

        (int256 price, uint256 refund) = umaOracle.settle(uint256(ctx.resTime), ctx.ancillary);
        _returnToPot(id, ctx.reportBond + ctx.challengeBond, refund);
        emit UmaDisputeSettled(id, price);

        if (price <= 0 || price > int256(uint256(ctx.outcomes))) {
            _handleInvalidPrice(id, ctx);
            _clearEscrowedBonds(id);
            return;
        }

        _applyUmaWinner(id, ctx, SafeCast.toUint8(SafeCast.toUint256(price)));
    }

    /// @notice Expires a stale UMA appeal that has been pending beyond the 30-day timeout.
    /// @dev Attempts best-effort settlement first; falls back to committee winner if that fails.
    /// @param id Market identifier.
    function expireUmaAppeal(uint256 id) external nonReentrant {
        UmaSettlementContext memory ctx = _loadPendingUmaContext(id);
        (, uint64 umaStartedAt,,) = pot.getAppealInfo(id);
        if (block.timestamp <= uint256(umaStartedAt) + UMA_STALE_TIMEOUT) revert E2();

        // Best-effort: attempt to settle first. If it succeeds, apply normal settlement path.
        int256 price = 0;
        uint256 refund = 0;
        try umaOracle.settle(uint256(ctx.resTime), ctx.ancillary) returns (int256 p, uint256 r) {
            price = p;
            refund = r;
        } catch {
            (,, lateFeeOwner[id],) = pot.getAppealInfo(id);
        }
        _returnToPot(id, ctx.reportBond + ctx.challengeBond, refund);
        emit UmaDisputeExpired(id);

        if (price > 0 && price <= int256(uint256(ctx.outcomes))) {
            _applyUmaWinner(id, ctx, SafeCast.toUint8(SafeCast.toUint256(price)));
            return;
        }

        _refundAppealBond(id);
        _refundBonds(ctx);
        pot.umaResolve(id, ctx.committeeWinner);
        _clearEscrowedBonds(id);
    }

    /// @notice Pays UMA's returned fee to the appellant when UMA answers after the appeal already expired.
    /// @dev The late answer itself is ignored: the market was resolved to the committee winner.
    function reclaimUmaFee(uint256 id) external nonReentrant {
        address appellant = lateFeeOwner[id];
        if (appellant == address(0)) revert E2();
        delete lateFeeOwner[id];

        // The winner is still the committee's, so this rebuilds the exact question that was sent.
        (,,,, uint64 resTime,,,,,,) = pot.getMkt(id);
        (, uint256 refund) = umaOracle.settle(uint256(resTime), ancillaryData(id));
        asset.safeTransfer(appellant, refund);
        emit UmaFeeReclaimed(id, appellant, refund);
    }

    /// @notice The question UMA voters see for a market under appeal, in UMA's MULTIPLE_CHOICE_QUERY format (UMIP-181).
    /// @dev Changes once the market resolves to a different winner than the committee's.
    function ancillaryData(uint256 id) public view returns (bytes memory) {
        (string memory desc, string memory cid,,, uint64 resTime,, uint8 outcomes, uint8 committeeWinner,,,) =
            pot.getMkt(id);
        UmaReportContext memory reportCtx = _loadReportContext(id, outcomes);

        string memory options;
        for (uint256 i = 1; i <= outcomes; ++i) {
            string memory n = Strings.toString(i);
            options = string.concat(options, i == 1 ? "" : ",", '["Outcome ', n, '","', n, '"]');
        }

        string memory context = string.concat(
            " --- Resolution timestamp: ",
            Strings.toString(uint256(resTime)),
            ". Metadata CID: ",
            _escapeJson(cid),
            ". Reported outcome: ",
            Strings.toString(uint256(reportCtx.reportedOutcome)),
            ". Challenged with outcome: ",
            Strings.toString(uint256(reportCtx.challengedOutcome)),
            ". Committee chose outcome: ",
            Strings.toString(uint256(committeeWinner)),
            ". Answer with the outcome that is correct, whoever chose it."
        );

        return bytes(
            string.concat(
                '{"title":"yPot market #',
                Strings.toString(id),
                " on chain ",
                Strings.toString(block.chainid),
                '","description":"',
                _escapeJson(desc),
                context,
                '","options":[',
                options,
                "]}"
            )
        );
    }

    // -------------------------------------------------------------------------
    // Internals
    // -------------------------------------------------------------------------

    /// @dev Moves the bonds (and UMA's returned fee) back to yPot, which pays everyone from there.
    function _returnToPot(uint256 id, uint256 bonds, uint256 refund) internal {
        asset.safeTransfer(address(pot), bonds + refund);
        if (refund > 0) {
            (,, address appellant,) = pot.getAppealInfo(id);
            pot.umaCreditPending(appellant, refund);
        }
    }

    function _applyUmaWinner(uint256 id, UmaSettlementContext memory ctx, uint8 umaWinner) internal {
        pot.umaResolve(id, umaWinner);
        _handleAppealBond(id, umaWinner != ctx.committeeWinner);
        _distributeBonds(id, ctx, umaWinner);
        _clearEscrowedBonds(id);
    }

    function _handleInvalidPrice(uint256 id, UmaSettlementContext memory ctx) internal {
        _refundAppealBond(id);
        _refundBonds(ctx);
        pot.umaCancel(id);
    }

    function _refundAppealBond(uint256 id) internal {
        _handleAppealBond(id, true);
    }

    function _handleAppealBond(uint256 id, bool refundAppellant) internal {
        (address appellant, uint256 bond) = pot.umaConsumeAppealBond(id);
        if (bond > 0) {
            pot.umaCreditPending(refundAppellant ? appellant : pot.treasury(), bond);
        }
    }

    function _loadStartContext(uint256 id) internal view returns (UmaStartContext memory ctx) {
        (,,,, uint64 resTime,, uint8 outcomes, uint8 committeeWinner, uint8 status,, uint256 principal) = pot.getMkt(id);
        (uint64 appealDeadline,,,) = pot.getAppealInfo(id);
        if (status != ST_APPEALABLE) revert E2();
        if (block.timestamp > uint256(appealDeadline)) revert E2();
        if (pot.getDisputeMode(id) == DISPUTE_UMA) revert E2();
        if (outcomes < 2) revert E2();
        if (committeeWinner == 0 || committeeWinner > outcomes) revert E2();

        UmaReportContext memory reportCtx = _loadReportContext(id, outcomes);
        if (
            reportCtx.reportBond == 0 || reportCtx.challengeBond == 0 || reportCtx.reportBond != reportCtx.challengeBond
        ) revert E2();

        ctx.resTime = resTime;
        ctx.outcomes = outcomes;
        ctx.committeeWinner = committeeWinner;
        ctx.reportedOutcome = reportCtx.reportedOutcome;
        ctx.challengedOutcome = reportCtx.challengedOutcome;
        ctx.principal = principal;
        ctx.reportBond = reportCtx.reportBond;
        ctx.challengeBond = reportCtx.challengeBond;
    }

    function _loadPendingUmaContext(uint256 id) internal view returns (UmaSettlementContext memory ctx) {
        (,,,, uint64 resTime,, uint8 outcomes, uint8 committeeWinner, uint8 status,,) = pot.getMkt(id);
        if (status != ST_UMA_PENDING) revert E2();
        if (pot.getDisputeMode(id) != DISPUTE_UMA) revert E2();
        if (outcomes < 2) revert E2();
        if (committeeWinner == 0 || committeeWinner > outcomes) revert E2();

        UmaReportContext memory reportCtx = _loadReportContext(id, outcomes);
        EscrowedBonds memory escrowed = _escrowedBonds[id];
        if (escrowed.reportBond == 0 || escrowed.challengeBond == 0 || escrowed.reportBond != escrowed.challengeBond) {
            revert E2();
        }

        ctx.resTime = resTime;
        ctx.outcomes = outcomes;
        ctx.committeeWinner = committeeWinner;
        ctx.reportedOutcome = reportCtx.reportedOutcome;
        ctx.challengedOutcome = reportCtx.challengedOutcome;
        ctx.reporter = reportCtx.reporter;
        ctx.challenger = reportCtx.challenger;
        ctx.reportBond = escrowed.reportBond;
        ctx.challengeBond = escrowed.challengeBond;
        ctx.ancillary = ancillaryData(id);
    }

    function _loadReportContext(uint256 id, uint8 outcomes) internal view returns (UmaReportContext memory reportCtx) {
        (
            address reporter,
            uint8 reportedOutcome,
            uint256 reportBond,,,
            address challenger,
            uint8 challengedOutcome,
            uint256 challengeBond
        ) = pot.getReport(id);

        if (reporter == address(0) || challenger == address(0)) revert E2();
        if (reportedOutcome == 0 || reportedOutcome > outcomes) revert E2();
        if (challengedOutcome == 0 || challengedOutcome > outcomes) revert E2();

        reportCtx.reportedOutcome = reportedOutcome;
        reportCtx.challengedOutcome = challengedOutcome;
        reportCtx.reportBond = reportBond;
        reportCtx.challengeBond = challengeBond;
        reportCtx.reporter = reporter;
        reportCtx.challenger = challenger;
    }

    /// @dev Market text comes from its creator: without escaping, a quote could break or rewrite the question.
    function _escapeJson(string memory input) internal pure returns (string memory) {
        bytes memory src = bytes(input);
        bytes memory out = new bytes(src.length * 2);
        uint256 n;
        for (uint256 i; i < src.length; ++i) {
            bytes1 c = src[i];
            if (c == '"' || c == "\\") out[n++] = "\\";
            out[n++] = uint8(c) < 0x20 ? bytes1(" ") : c;
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
        return string(out);
    }

    function _distributeBonds(uint256 id, UmaSettlementContext memory ctx, uint8 winner) internal {
        uint256 amount = ctx.reportBond + ctx.challengeBond;
        address to;
        address loser;
        uint256 loserBond;
        if (winner == ctx.reportedOutcome) {
            (to, loser, loserBond) = (ctx.reporter, ctx.challenger, ctx.challengeBond);
        } else if (winner == ctx.challengedOutcome) {
            (to, loser, loserBond) = (ctx.challenger, ctx.reporter, ctx.reportBond);
        } else {
            pot.umaCreditPending(pot.treasury(), amount);
            return;
        }

        uint256 rake = Math.mulDiv(loserBond, pot.disputeRakeBps(), BPS);
        if (rake > 0) {
            pot.umaCreditPending(pot.treasury(), rake);
            emit DisputeRaked(id, loser, rake);
        }
        pot.umaCreditPending(to, amount - rake);
    }

    function _refundBonds(UmaSettlementContext memory ctx) internal {
        pot.umaCreditPending(ctx.reporter, ctx.reportBond);
        pot.umaCreditPending(ctx.challenger, ctx.challengeBond);
    }

    function _clearEscrowedBonds(uint256 id) internal {
        delete _escrowedBonds[id];
    }
}
