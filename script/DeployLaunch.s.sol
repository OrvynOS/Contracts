// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OrvynNFTLaunchpad} from "../src/launch/OrvynNFTLaunchpad.sol";
import {OrvynNFTMarket} from "../src/launch/OrvynNFTMarket.sol";
import {OrvynTokenLauncher} from "../src/launch/OrvynTokenLauncher.sol";

/// Deploys the NFT launchpad, the NFT market and the token launcher on BSC (none upgradeable). The
/// token launcher stays switched off until the owner calls `activate` with the ORVYN/WBNB V2 pair
/// and the WBNB/USDC V3 pool. Env: DEPLOYER_PRIVATE_KEY, ORVYN_OWNER, ORVYN_TREASURY,
/// AGENT_ID_REGISTRY (Binance Agent ID: 0x60b9262456de011f7d15a54cdd8c48baaa8b022f).
contract DeployLaunch is Script {
    address constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address constant PANCAKE_V3_POSITIONS = 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;

    function run() external {
        address registry = vm.envAddress("AGENT_ID_REGISTRY");
        address owner = vm.envAddress("ORVYN_OWNER");
        address treasury = vm.envAddress("ORVYN_TREASURY");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynNFTLaunchpad pad = new OrvynNFTLaunchpad(registry, vm.envAddress("ORVYN_POINTS_CONTRACT"), treasury, owner);
        OrvynNFTMarket market = new OrvynNFTMarket(registry, treasury, owner);
        OrvynTokenLauncher launcher = new OrvynTokenLauncher(registry, PANCAKE_V3_FACTORY, PANCAKE_V3_POSITIONS, WBNB, USDC, treasury, owner);
        vm.stopBroadcast();
        console.log("OrvynNFTLaunchpad", address(pad));
        console.log("OrvynNFTCollection implementation", pad.implementation());
        console.log("OrvynNFTMarket", address(market));
        console.log("OrvynTokenLauncher", address(launcher));
    }
}
