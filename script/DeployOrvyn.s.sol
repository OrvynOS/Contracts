// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {Orvyn} from "../src/token/Orvyn.sol";

/// Deploys the Orvyn token (ORVYN) on BSC: 1B to the owner, its ORVYN/WBNB pair created on
/// PancakeSwap V2 without liquidity. Env: DEPLOYER_PRIVATE_KEY, ORVYN_OWNER, ORVYN_MARKETING_WALLET,
/// ORVYN_MAX_WALLET and ORVYN_MAX_TRANSFER (whole tokens). PancakeSwap V2 router:
/// 0x10ED43C718714eb63d5aA57B78B54704E256024E.
contract DeployOrvyn is Script {
    address constant ROUTER = 0x10ED43C718714eb63d5aA57B78B54704E256024E;

    function run() external {
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        Orvyn t = new Orvyn(
            vm.envAddress("ORVYN_OWNER"),
            ROUTER,
            vm.envAddress("ORVYN_MARKETING_WALLET"),
            vm.envUint("ORVYN_MAX_WALLET") * 1 ether,
            vm.envUint("ORVYN_MAX_TRANSFER") * 1 ether
        );
        vm.stopBroadcast();
        console.log("Orvyn", address(t));
        console.log("pair", t.pair());
    }
}
