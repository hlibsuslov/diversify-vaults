// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {DiversifyVault} from "./DiversifyVault.sol";

/// @title DiversifyVaultFactory
/// @notice Deploys one EIP-1167 clone of the vault implementation per (owner, salt) at an address that is known before
/// deployment, so a user can deposit before the vault exists. Only the owner can deploy their own vault, so nobody can
/// front-run the deployment with different policy parameters.
/// The factory has no owner, no admin functions and no state besides the immutable implementation address.
contract DiversifyVaultFactory {
    /// @notice The vault logic every clone delegates to. Deployed by this factory's constructor, so its code is
    /// exactly the `DiversifyVault` source verified together with the factory.
    address public immutable implementation;

    event VaultCreated(address indexed owner, address indexed vault, bytes32 salt, address operator);

    error NotVaultOwner();
    error VaultAlreadyDeployed(address vault);

    constructor() {
        implementation = address(new DiversifyVault());
    }

    /// @notice Address `create(owner, salt, ...)` will deploy to. The salt is namespaced by `owner`.
    function predict(address owner, bytes32 salt) public view returns (address) {
        return Clones.predictDeterministicAddress(implementation, _cloneSalt(owner, salt), address(this));
    }

    /// @notice Deploys and initializes the vault for `owner`. Callable only by `owner` itself.
    function create(address owner, bytes32 salt, DiversifyVault.InitParams calldata params)
        external
        returns (address vault)
    {
        if (msg.sender != owner) revert NotVaultOwner();
        vault = predict(owner, salt);
        if (vault.code.length != 0) revert VaultAlreadyDeployed(vault);

        Clones.cloneDeterministic(implementation, _cloneSalt(owner, salt));
        DiversifyVault(payable(vault)).initialize(owner, params);
        emit VaultCreated(owner, vault, salt, params.operator);
    }

    function _cloneSalt(address owner, bytes32 salt) private pure returns (bytes32) {
        return keccak256(abi.encode(owner, salt));
    }
}
