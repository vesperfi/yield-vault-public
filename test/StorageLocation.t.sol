// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {WhitelistedYieldVault} from "src/WhitelistedYieldVault.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {Constants} from "test/helpers/Constants.sol";

/// @dev Pins each ERC-7201 slot to the namespace in its `@custom:storage-location` annotation.
contract StorageLocation_Test is Test {
    WhitelistedYieldVault private vault;

    function setUp() public {
        vault = new WhitelistedYieldVault();
        vm.store(address(vault), Constants.INITIALIZABLE_STORAGE, bytes32(uint256(0)));
        vault.initialize("Whitelisted Vault", "wVault", address(new MockERC20()), address(this));
    }

    function _erc7201(string memory id_) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(id_))) - 1)) & ~bytes32(uint256(0xff));
    }

    function test_yieldVaultStorageLocation() public {
        address rewards = makeAddr("rewards");
        // `_vaultRewards` is the first field of VaultStorage
        vm.store(address(vault), _erc7201("vault.storage.YieldVault"), bytes32(uint256(uint160(rewards))));
        assertEq(vault.vaultRewards(), rewards);
    }

    function test_whitelistStorageLocation() public {
        vault.addToWhitelist(makeAddr("alice"));
        // `_whitelisted._values.length` is the first slot of WhitelistStorage
        assertEq(uint256(vm.load(address(vault), _erc7201("vault.storage.WhitelistedYieldVault"))), 1);
    }

    function test_shutdownableStorageLocation() public {
        vault.shutdown();
        assertEq(uint256(vm.load(address(vault), _erc7201("vesper.storage.Shutdownable"))), 1);
    }
}
