// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";

import {DiversifyVaultFactory} from "../src/DiversifyVaultFactory.sol";

/// @notice Deploys the factory (which deploys the vault implementation in its constructor).
/// TESTNETS AND LOCAL ANVIL ONLY: the script refuses every other chain. A mainnet deployment is a separate, explicit
/// decision (see docs/NON_CUSTODIAL.md, "Before mainnet") and must not be unlocked by editing this list casually.
///
///   anvil
///   forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil key>
///   forge script script/Deploy.s.sol --rpc-url $SEPOLIA_RPC --broadcast --account <keystore name>
contract Deploy is Script {
    uint256 internal constant ANVIL = 31337;
    uint256 internal constant SEPOLIA = 11155111;
    uint256 internal constant BSC_TESTNET = 97;

    error ChainNotAllowed(uint256 chainId);

    function run() external returns (DiversifyVaultFactory factory) {
        uint256 id = block.chainid;
        if (id != ANVIL && id != SEPOLIA && id != BSC_TESTNET) revert ChainNotAllowed(id);

        vm.startBroadcast();
        factory = new DiversifyVaultFactory();
        vm.stopBroadcast();

        console.log("chain id                   ", id);
        console.log("DiversifyVaultFactory         ", address(factory));
        console.log("DiversifyVault implementation ", factory.implementation());
    }
}
