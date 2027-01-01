// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {yPotUmaConnectorTest} from "test/yPotUmaConnector.t.sol";

interface IUmaOO {
    function finder() external view returns (address);
}

interface IFinder {
    function getImplementationAddress(bytes32 name) external view returns (address);
}

/**
 * @notice Runs every connector test on UMA's deployed contracts and the chain's real USDC, on a local fork.
 * @dev Only the voters' decision is simulated: a real vote takes days. Requests, fees, disputes and payouts are real.
 *
 *   FORK_RPC_URL       — required, otherwise these tests are reported as skipped
 *   FORK_UMA_OO        — OptimisticOracleV2 (default: Base)
 *   FORK_USDC          — USDC (default: Base)
 *   FORK_BLOCK_NUMBER  — optional pinned block
 *   FORK_REQUIRED=true — fail instead of skipping when FORK_RPC_URL is missing
 *
 *   Base:     OO 0x880d041D67aaB3B062995d11d4aD9c1018A3b02f
 *   Ethereum: OO 0xA0Ae6609447e57a42c51B50EAe921D701823FFAe, USDC 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48
 */
contract yPotUmaForkTest is yPotUmaConnectorTest {
    function setUp() public override {
        string memory rpc = vm.envOr("FORK_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("FORK_REQUIRED", false), "FORK_RPC_URL is missing");
            vm.skip(true);
        }
        uint256 blockNumber = vm.envOr("FORK_BLOCK_NUMBER", uint256(0));
        if (blockNumber == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, blockNumber);

        umaOO = vm.envOr("FORK_UMA_OO", 0x880d041D67aaB3B062995d11d4aD9c1018A3b02f);
        usdc = IERC20(vm.envOr("FORK_USDC", 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913));
        _deploy();
    }

    function _vote(uint256, int256 answer) internal override {
        address dvm = IFinder(IUmaOO(umaOO).finder()).getImplementationAddress("Oracle");
        vm.mockCall(dvm, abi.encodeWithSignature("hasPrice(bytes32,uint256,bytes)"), abi.encode(true));
        vm.mockCall(dvm, abi.encodeWithSignature("getPrice(bytes32,uint256,bytes)"), abi.encode(answer));
    }
}
