// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OrvynPoints, IAgentIdBalance} from "../src/OrvynPoints.sol";

/// Deploys Orvyn Points on BSC (owner + operator, not upgradeable). Env: DEPLOYER_PRIVATE_KEY,
/// ORVYN_OWNER, ORVYN_POINTS_OPERATOR,
/// AGENT_ID_REGISTRY (Binance Agent ID: 0x60b9262456de011f7d15a54cdd8c48baaa8b022f).
contract DeployPoints is Script {
    function run() external {
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynPoints p = new OrvynPoints(IAgentIdBalance(vm.envAddress("AGENT_ID_REGISTRY")), vm.envAddress("ORVYN_OWNER"), vm.envAddress("ORVYN_POINTS_OPERATOR"));
        vm.stopBroadcast();
        console.log("OrvynPoints", address(p));
    }
}
