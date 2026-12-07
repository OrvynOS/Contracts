// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OrvynNFTLaunchpad} from "../src/launch/OrvynNFTLaunchpad.sol";
import {OrvynGenesis} from "../src/launch/OrvynGenesis.sol";

/// Deploys the NFT launchpad with free, fixed and rising prices (replacing the first one, which had
/// only fixed prices and no collections) and Orvyn Genesis (closed until the owner sets ORVYN).
/// Env: DEPLOYER_PRIVATE_KEY, ORVYN_OWNER, ORVYN_TREASURY, AGENT_ID_REGISTRY, ORVYN_POINTS_CONTRACT,
/// GENESIS_BASE_URI.
contract DeployGenesis is Script {
    function run() external {
        address registry = vm.envAddress("AGENT_ID_REGISTRY");
        address owner = vm.envAddress("ORVYN_OWNER");
        address treasury = vm.envAddress("ORVYN_TREASURY");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynNFTLaunchpad pad = new OrvynNFTLaunchpad(registry, vm.envAddress("ORVYN_POINTS_CONTRACT"), treasury, owner);
        OrvynGenesis genesis = new OrvynGenesis(registry, vm.envAddress("ORVYN_POINTS_CONTRACT"), treasury, owner, vm.envString("GENESIS_BASE_URI"), 500);
        vm.stopBroadcast();
        console.log("OrvynNFTLaunchpad", address(pad));
        console.log("OrvynNFTCollection implementation", pad.implementation());
        console.log("OrvynGenesis", address(genesis));
    }
}
