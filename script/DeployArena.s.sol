// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OrvynArena} from "../src/OrvynArena.sol";

/// Deploys Orvyn Arena (stakes for Ace and Kizuna) on BSC, on its own: the other contracts are
/// already live.
///
///   forge script script/DeployArena.s.sol --rpc-url bsc --broadcast --verify
///
/// Env: DEPLOYER_PRIVATE_KEY, ORVYN_OWNER, ORVYN_OPERATOR (the key the API signs tickets and
/// settles with), optionally ORVYN_ARENA_FEE_BPS (default 500 = 5%), ORVYN_ARENA_MIN / _MAX
/// (stake limits in whole dollars, default 1 and 500).
contract DeployArena is Script {
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;

    function run() external {
        address owner = vm.envAddress("ORVYN_OWNER");
        address operator = vm.envAddress("ORVYN_OPERATOR");
        uint16 fee = uint16(vm.envOr("ORVYN_ARENA_FEE_BPS", uint256(500)));
        uint256 min = vm.envOr("ORVYN_ARENA_MIN", uint256(1)) * 1e18;
        uint256 max = vm.envOr("ORVYN_ARENA_MAX", uint256(500)) * 1e18;
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(key);

        vm.startBroadcast(key);
        OrvynArena arena = OrvynArena(address(new ERC1967Proxy(address(new OrvynArena()), abi.encodeCall(OrvynArena.initialize, (deployer, fee)))));
        arena.setToken(vm.envOr("ORVYN_USDT", USDT), min, max);
        arena.setToken(vm.envOr("ORVYN_USDC", USDC), min, max);
        arena.addOperator(operator);
        if (owner != deployer) arena.transferOwnership(owner);
        vm.stopBroadcast();
        console.log("OrvynArena", address(arena));
    }
}
