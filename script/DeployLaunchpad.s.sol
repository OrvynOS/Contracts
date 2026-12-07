// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OrvynNFTLaunchpad} from "../src/launch/OrvynNFTLaunchpad.sol";

/// Deploys the NFT launchpad alone (free, fixed and rising prices, and a creator-set minimum of
/// Orvyn Points to mint). Env: DEPLOYER_PRIVATE_KEY, ORVYN_OWNER, ORVYN_TREASURY, AGENT_ID_REGISTRY,
/// ORVYN_POINTS_CONTRACT.
contract DeployLaunchpad is Script {
    function run() external {
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynNFTLaunchpad pad = new OrvynNFTLaunchpad(vm.envAddress("AGENT_ID_REGISTRY"), vm.envAddress("ORVYN_POINTS_CONTRACT"), vm.envAddress("ORVYN_TREASURY"), vm.envAddress("ORVYN_OWNER"));
        vm.stopBroadcast();
        console.log("OrvynNFTLaunchpad", address(pad));
        console.log("OrvynNFTCollection implementation", pad.implementation());
    }
}
