// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OrvynNFTMarket} from "../src/launch/OrvynNFTMarket.sol";

/// Deploys the NFT market alone (v2: bulk listing, sweep and collection offers). Env:
/// DEPLOYER_PRIVATE_KEY, ORVYN_OWNER, ORVYN_TREASURY, AGENT_ID_REGISTRY.
contract DeployNftMarket is Script {
    function run() external {
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynNFTMarket market = new OrvynNFTMarket(vm.envAddress("AGENT_ID_REGISTRY"), vm.envAddress("ORVYN_TREASURY"), vm.envAddress("ORVYN_OWNER"));
        vm.stopBroadcast();
        console.log("OrvynNFTMarket", address(market));
    }
}
