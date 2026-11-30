// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {OrvynMarket} from "../src/OrvynMarket.sol";

/// Deploys OrvynMarket on BSC (not upgradeable). Env: DEPLOYER_PRIVATE_KEY, ORVYN_OWNER and
/// ORVYN_MARKET_SIGNER, the address of the API's quote key (it can't move money).
contract DeployMarket is Script {
    function run() external {
        address[] memory tokens = new address[](2);
        tokens[0] = 0x55d398326f99059fF775485246999027B3197955; // USDT
        tokens[1] = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d; // USDC
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynMarket m = new OrvynMarket(vm.envAddress("ORVYN_OWNER"), vm.envAddress("ORVYN_MARKET_SIGNER"), tokens);
        vm.stopBroadcast();
        console.log("OrvynMarket", address(m));
    }
}
