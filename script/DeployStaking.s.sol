// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OrvynStaking} from "../src/OrvynStaking.sol";

/// Deploys ORVYN staking on BSC, once the token is live (no owner, not upgradeable).
/// Env: DEPLOYER_PRIVATE_KEY, ORVYN_TOKEN_CONTRACT.
contract DeployStaking is Script {
    function run() external {
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        OrvynStaking s = new OrvynStaking(IERC20(vm.envAddress("ORVYN_TOKEN_CONTRACT")));
        vm.stopBroadcast();
        console.log("OrvynStaking", address(s));
    }
}
