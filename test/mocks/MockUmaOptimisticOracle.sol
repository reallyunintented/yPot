// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @notice UMA OptimisticOracleV2 stand-in with the real signatures, state checks and money flow.
 * @dev Also plays UMA's Finder and Store. `test/yPotUmaFork.t.sol` runs the same flow on the deployed contracts.
 */
contract MockUmaOptimisticOracle {
    using SafeERC20 for IERC20;

    struct Request {
        IERC20 currency;
        address proposer;
        address disputer;
        bool settled;
        int256 proposedPrice;
        int256 resolvedPrice;
        uint256 bond;
        uint256 finalFee;
    }

    struct Answer {
        bool set;
        int256 price;
    }

    mapping(bytes32 => Request) public requests;
    mapping(bytes32 => Answer) public answers;
    uint256 public finalFee;
    bool public revertOnSettle;

    // ---- Test controls ----

    function setFinalFee(uint256 fee) external {
        finalFee = fee;
    }

    function setRevertOnSettle(bool v) external {
        revertOnSettle = v;
    }

    /// @dev The voters' answer. Without one, voters confirm the proposal.
    function setAnswer(bytes calldata ancillaryData, int256 price) external {
        answers[keccak256(ancillaryData)] = Answer(true, price);
    }

    // ---- Finder and Store ----

    function finder() external view returns (address) {
        return address(this);
    }

    function getImplementationAddress(bytes32 name) external view returns (address) {
        require(name == "Store", "unknown interface");
        return address(this);
    }

    function computeFinalFee(address) external view returns (uint256) {
        return finalFee;
    }

    // ---- OptimisticOracleV2 ----

    function requestPrice(
        bytes32 identifier,
        uint256 timestamp,
        bytes calldata ancillaryData,
        address currency,
        uint256 reward
    ) external returns (uint256) {
        Request storage r = requests[_id(msg.sender, identifier, timestamp, ancillaryData)];
        require(address(r.currency) == address(0), "requestPrice: Invalid");
        require(timestamp <= block.timestamp, "Timestamp in future");
        require(ancillaryData.length <= 8139, "Ancillary Data too long");
        require(reward == 0, "reward not mocked");
        r.currency = IERC20(currency);
        r.bond = finalFee;
        r.finalFee = finalFee;
        return finalFee * 2;
    }

    function setBond(bytes32 identifier, uint256 timestamp, bytes calldata ancillaryData, uint256 bond)
        external
        returns (uint256)
    {
        Request storage r = requests[_id(msg.sender, identifier, timestamp, ancillaryData)];
        require(address(r.currency) != address(0) && r.proposer == address(0), "setBond: Requested");
        r.bond = bond;
        return bond + r.finalFee;
    }

    function proposePrice(
        address requester,
        bytes32 identifier,
        uint256 timestamp,
        bytes calldata ancillaryData,
        int256 proposedPrice
    ) external returns (uint256 total) {
        Request storage r = requests[_id(requester, identifier, timestamp, ancillaryData)];
        require(address(r.currency) != address(0) && r.proposer == address(0), "proposePriceFor: Requested");
        r.proposer = msg.sender;
        r.proposedPrice = proposedPrice;
        total = r.bond + r.finalFee;
        if (total > 0) r.currency.safeTransferFrom(msg.sender, address(this), total);
    }

    function disputePrice(address requester, bytes32 identifier, uint256 timestamp, bytes calldata ancillaryData)
        external
        returns (uint256 total)
    {
        Request storage r = requests[_id(requester, identifier, timestamp, ancillaryData)];
        require(r.proposer != address(0) && r.disputer == address(0), "disputePriceFor: Proposed");
        r.disputer = msg.sender;
        total = r.bond + r.finalFee;
        if (total > 0) r.currency.safeTransferFrom(msg.sender, address(this), total);
    }

    /// @dev Like UMA: anyone may call it, and it returns the payout, not the answer.
    function settle(address requester, bytes32 identifier, uint256 timestamp, bytes calldata ancillaryData)
        external
        returns (uint256)
    {
        return _settle(requests[_id(requester, identifier, timestamp, ancillaryData)], ancillaryData);
    }

    function settleAndGetPrice(bytes32 identifier, uint256 timestamp, bytes calldata ancillaryData)
        external
        returns (int256)
    {
        Request storage r = requests[_id(msg.sender, identifier, timestamp, ancillaryData)];
        if (!r.settled) _settle(r, ancillaryData);
        return r.resolvedPrice;
    }

    function _settle(Request storage r, bytes calldata ancillaryData) internal returns (uint256 payout) {
        require(!revertOnSettle && r.disputer != address(0) && !r.settled, "_settle: not settleable");
        r.settled = true;
        Answer memory a = answers[keccak256(ancillaryData)];
        r.resolvedPrice = a.set ? a.price : r.proposedPrice;
        // UMA keeps one final fee and half of the loser's bond.
        payout = r.bond + (r.bond - r.bond / 2) + r.finalFee;
        if (payout > 0) r.currency.safeTransfer(r.resolvedPrice == r.proposedPrice ? r.proposer : r.disputer, payout);
    }

    function _id(address requester, bytes32 identifier, uint256 timestamp, bytes calldata ancillaryData)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(requester, identifier, timestamp, ancillaryData));
    }
}
