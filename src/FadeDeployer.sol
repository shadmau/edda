// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";

import {IFadeDeployer, FadeHook} from "./FadeHook.sol";

/// @title FadeDeployer
/// @notice CREATE2 deployer for FadeHook: same address on every chain.
/// @dev The hook reads its parameters from here. The salt must start with the caller's address.
contract FadeDeployer is IFadeDeployer {
    IPoolManager private _poolManager;
    address private _owner;

    error SaltNotOwned();
    error BadParameters();

    function parameters() external view returns (IPoolManager, address) {
        return (_poolManager, _owner);
    }

    function deploy(bytes32 salt, IPoolManager poolManager, address owner) external returns (FadeHook hook) {
        if (address(bytes20(salt)) != msg.sender) revert SaltNotOwned();
        // A hook deployed with a wrong owner or PoolManager would occupy the address for good.
        if (owner == address(0) || address(poolManager).code.length == 0) revert BadParameters();
        (_poolManager, _owner) = (poolManager, owner);
        hook = new FadeHook{salt: salt}();
        delete _poolManager;
        delete _owner;
    }

    /// @notice Address `deploy` gives the hook for `salt`.
    function computeAddress(bytes32 salt) external view returns (address) {
        bytes32 hash =
            keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, keccak256(type(FadeHook).creationCode)));
        return address(uint160(uint256(hash)));
    }
}
