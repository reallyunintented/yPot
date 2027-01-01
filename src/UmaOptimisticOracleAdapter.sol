// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @dev The parts of UMA's deployed OptimisticOracleV2 used here.
interface IOptimisticOracleV2 {
    function finder() external view returns (address);

    function requestPrice(
        bytes32 identifier,
        uint256 timestamp,
        bytes memory ancillaryData,
        address currency,
        uint256 reward
    ) external returns (uint256 totalBond);

    function setBond(bytes32 identifier, uint256 timestamp, bytes memory ancillaryData, uint256 bond)
        external
        returns (uint256 totalBond);

    function proposePrice(
        address requester,
        bytes32 identifier,
        uint256 timestamp,
        bytes memory ancillaryData,
        int256 proposedPrice
    ) external returns (uint256 totalBond);

    function disputePrice(address requester, bytes32 identifier, uint256 timestamp, bytes memory ancillaryData)
        external
        returns (uint256 totalBond);

    function settleAndGetPrice(bytes32 identifier, uint256 timestamp, bytes memory ancillaryData)
        external
        returns (int256);
}

interface IUmaFinder {
    function getImplementationAddress(bytes32 interfaceName) external view returns (address);
}

interface IUmaStore {
    /// @dev Returns FixedPoint.Unsigned, a struct with one uint256: same encoding.
    function computeFinalFee(address currency) external view returns (uint256);
}

/**
 * @title UmaOptimisticOracleAdapter
 * @notice Sends a question straight to a UMA token-holder vote (the DVM) through Optimistic Oracle V2.
 * @dev UMA only votes on disputed proposals, so `escalate` requests, proposes and disputes in one call.
 *
 * Money: this contract is both proposer and disputer, so a UMA bond would deter nobody, and UMA burns half of it.
 * The bond is therefore zero. What remains is UMA's final fee, paid once per side: one is kept by UMA, the other
 * comes back at settlement and goes to the requester.
 */
contract UmaOptimisticOracleAdapter is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error ZeroAddress();
    error RequestSlotUsed();
    error AlreadySettled();

    event RequesterSet(address indexed account, bool allowed);
    event Escalated(address indexed requester, uint256 timestamp, bytes ancillaryData, int256 proposedPrice);
    event Settled(address indexed requester, uint256 timestamp, int256 resolvedPrice, uint256 refund);

    struct Request {
        address requester;
        bool settled;
        uint256 refund;
    }

    IOptimisticOracleV2 public immutable optimisticOracle;
    IERC20 public immutable currency;
    bytes32 public immutable identifier;

    mapping(address => bool) public requesters;
    mapping(bytes32 => Request) public requests;

    /// @param _optimisticOracle UMA OptimisticOracleV2 address on this chain.
    /// @param _currency Token for UMA's fee. Must be on UMA's collateral whitelist.
    /// @param _identifier UMA price identifier. yPotUma needs MULTIPLE_CHOICE_QUERY.
    /// @param _requesters Initial addresses allowed to escalate.
    constructor(address _optimisticOracle, IERC20 _currency, bytes32 _identifier, address[] memory _requesters)
        Ownable(msg.sender)
    {
        if (_optimisticOracle == address(0) || address(_currency) == address(0)) revert ZeroAddress();
        optimisticOracle = IOptimisticOracleV2(_optimisticOracle);
        currency = _currency;
        identifier = _identifier;

        for (uint256 i; i < _requesters.length; ++i) {
            if (_requesters[i] == address(0)) revert ZeroAddress();
            requesters[_requesters[i]] = true;
            emit RequesterSet(_requesters[i], true);
        }

        // Fails here, not at the first appeal, if the address is not a UMA oracle.
        escalationCost();

        _currency.forceApprove(_optimisticOracle, type(uint256).max);
    }

    /// @notice Adds or removes a requester from the allowlist.
    function setRequester(address account, bool allowed) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        requesters[account] = allowed;
        emit RequesterSet(account, allowed);
    }

    /// @notice Amount `escalate` pulls from the requester: UMA's current final fee for both sides.
    function escalationCost() public view returns (uint256) {
        address store = IUmaFinder(optimisticOracle.finder()).getImplementationAddress("Store");
        return 2 * IUmaStore(store).computeFinalFee(address(currency));
    }

    /// @notice Puts a question to a UMA vote.
    /// @dev Caller must have approved `escalationCost()` of `currency` to this contract.
    function escalate(uint256 timestamp, bytes calldata ancillaryData, int256 proposedPrice) external nonReentrant {
        if (!requesters[msg.sender]) revert Unauthorized();

        Request storage r = requests[_requestId(timestamp, ancillaryData)];
        if (r.requester != address(0)) revert RequestSlotUsed();
        r.requester = msg.sender;

        optimisticOracle.requestPrice(identifier, timestamp, ancillaryData, address(currency), 0);
        // With a zero bond, the total per side is exactly UMA's final fee.
        uint256 fee = optimisticOracle.setBond(identifier, timestamp, ancillaryData, 0);
        r.refund = fee;

        currency.safeTransferFrom(msg.sender, address(this), 2 * fee);
        optimisticOracle.proposePrice(address(this), identifier, timestamp, ancillaryData, proposedPrice);
        optimisticOracle.disputePrice(address(this), identifier, timestamp, ancillaryData);

        emit Escalated(msg.sender, timestamp, ancillaryData, proposedPrice);
    }

    /// @notice Returns UMA's answer and sends the returned fee to the requester. Reverts until the vote is over.
    /// @dev Anyone may have settled on the oracle directly before this call. The refund then already sits here, so it
    ///      is taken from the recorded amount and not from a balance difference.
    function settle(uint256 timestamp, bytes calldata ancillaryData)
        external
        nonReentrant
        returns (int256 resolvedPrice, uint256 refund)
    {
        Request storage r = requests[_requestId(timestamp, ancillaryData)];
        if (r.requester != msg.sender) revert Unauthorized();
        if (r.settled) revert AlreadySettled();
        r.settled = true;

        resolvedPrice = optimisticOracle.settleAndGetPrice(identifier, timestamp, ancillaryData);
        refund = r.refund;
        currency.safeTransfer(msg.sender, refund);

        emit Settled(msg.sender, timestamp, resolvedPrice, refund);
    }

    function _requestId(uint256 timestamp, bytes calldata ancillaryData) internal pure returns (bytes32) {
        return keccak256(abi.encode(timestamp, ancillaryData));
    }
}
