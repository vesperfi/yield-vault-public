// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {YieldVaultFactory} from "src/YieldVaultFactory.sol";
import {YieldVault} from "src/YieldVault.sol";
import {WhitelistedYieldVault} from "src/WhitelistedYieldVault.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";

contract YieldVaultFactoryTest is Test {
    YieldVaultFactory factory;
    YieldVault implementation;
    WhitelistedYieldVault whitelistedImplementation;
    MockERC20 asset;

    address owner = makeAddr("owner");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address newOwner = makeAddr("newOwner");

    string constant VAULT_NAME = "Yield Vault ETH";
    string constant VAULT_SYMBOL = "yvETH";

    function setUp() public {
        // Deploy implementation
        implementation = new YieldVault();
        whitelistedImplementation = new WhitelistedYieldVault();

        // Deploy factory with owner
        vm.prank(owner);
        factory = new YieldVaultFactory(address(implementation), address(whitelistedImplementation), owner);

        // Deploy mock asset
        asset = new MockERC20();
    }

    /*/////////////////////////////////////////////////////////////
                        Create Upgradable Vault Tests
    /////////////////////////////////////////////////////////////*/

    function test_createVault_upgradable() public {
        vm.prank(owner);
        address vault = factory.createVault(VAULT_NAME, VAULT_SYMBOL, address(asset), address(this));

        assertNotEq(vault, address(0));
        assertNotEq(vault, address(implementation));

        // Verify vault is a proxy
        YieldVault vaultContract = YieldVault(vault);
        assertEq(vaultContract.asset(), address(asset));
        assertEq(vaultContract.name(), VAULT_NAME);
        assertEq(vaultContract.symbol(), VAULT_SYMBOL);
        assertEq(vaultContract.owner(), address(this)); // msg.sender is the test contract
    }

    function test_createVault_upgradable_differentAssets() public {
        MockERC20 asset2 = new MockERC20();
        vm.startPrank(owner);
        address vault1 = factory.createVault(VAULT_NAME, VAULT_SYMBOL, address(asset), address(this));
        address vault2 = factory.createVault(VAULT_NAME, VAULT_SYMBOL, address(asset2), address(this));
        vm.stopPrank();

        assertNotEq(vault1, vault2);

        YieldVault vaultContract1 = YieldVault(vault1);
        YieldVault vaultContract2 = YieldVault(vault2);

        assertEq(vaultContract1.asset(), address(asset));
        assertEq(vaultContract2.asset(), address(asset2));
    }

    function test_createWhitelistedVault() public {
        WhitelistedYieldVault whitelistedImpl = new WhitelistedYieldVault();
        vm.prank(owner);
        factory.updateWhitelistedImplementation(address(whitelistedImpl));

        // vault address is unknown before call; ignore first topic, check rest and data
        vm.expectEmit(false, true, true, true);
        emit YieldVaultFactory.WhitelistedVaultCreated(
            address(0),
            VAULT_NAME,
            VAULT_SYMBOL,
            address(asset),
            address(this)
        );

        vm.prank(owner);
        address vault = factory.createWhitelistedVault(VAULT_NAME, VAULT_SYMBOL, address(asset), address(this));

        WhitelistedYieldVault vaultContract = WhitelistedYieldVault(vault);
        assertEq(vaultContract.asset(), address(asset));
        assertEq(vaultContract.name(), VAULT_NAME);
        assertEq(vaultContract.symbol(), VAULT_SYMBOL);
        assertEq(vaultContract.owner(), address(this));
    }

    function test_createWhitelistedVault_revertWhen_implementationNotSet() public {
        vm.prank(owner);
        YieldVaultFactory _factory = new YieldVaultFactory(address(implementation), address(0), owner);

        vm.expectRevert(YieldVaultFactory.AddressIsNull.selector);
        vm.prank(owner);
        _factory.createWhitelistedVault(VAULT_NAME, VAULT_SYMBOL, address(asset), address(this));
    }

    /*/////////////////////////////////////////////////////////////
                    Update Implementation Tests
    /////////////////////////////////////////////////////////////*/

    function test_updateImplementation() public {
        YieldVault newImplementation = new YieldVault();

        vm.expectEmit(true, true, false, false);
        emit YieldVaultFactory.ImplementationUpdated(address(implementation), address(newImplementation));

        vm.prank(owner);
        factory.updateImplementation(address(newImplementation));

        assertEq(factory.vaultImplementation(), address(newImplementation));
    }

    function test_updateImplementation_revertWhen_callerIsNotOwner() public {
        YieldVault newImplementation = new YieldVault();

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        factory.updateImplementation(address(newImplementation));
    }

    function test_updateImplementation_revertWhen_typeMismatch() public {
        vm.expectRevert(YieldVaultFactory.ImplementationTypeMismatch.selector);
        vm.prank(owner);
        factory.updateImplementation(address(whitelistedImplementation));
    }

    function test_updateImplementation_revertWhen_vaultTypeIsMissing() public {
        // a contract without vaultType(), e.g. the asset token
        vm.expectRevert(YieldVaultFactory.ImplementationTypeMismatch.selector);
        vm.prank(owner);
        factory.updateImplementation(address(asset));
    }

    function test_updateWhitelistedImplementation() public {
        WhitelistedYieldVault newImplementation = new WhitelistedYieldVault();

        vm.expectEmit(true, true, false, false);
        emit YieldVaultFactory.WhitelistedImplementationUpdated(
            factory.whitelistedVaultImplementation(),
            address(newImplementation)
        );

        vm.prank(owner);
        factory.updateWhitelistedImplementation(address(newImplementation));

        assertEq(factory.whitelistedVaultImplementation(), address(newImplementation));
    }

    function test_updateWhitelistedImplementation_revertWhen_callerIsNotOwner() public {
        WhitelistedYieldVault newImplementation = new WhitelistedYieldVault();

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        factory.updateWhitelistedImplementation(address(newImplementation));
    }

    function test_updateWhitelistedImplementation_revertWhen_typeMismatch() public {
        // WhitelistedYieldVault inherits YieldVault, so a plain vault must still be rejected
        vm.expectRevert(YieldVaultFactory.ImplementationTypeMismatch.selector);
        vm.prank(owner);
        factory.updateWhitelistedImplementation(address(implementation));
    }

    /*/////////////////////////////////////////////////////////////
                        Constructor Tests
    /////////////////////////////////////////////////////////////*/

    function test_constructor_revertWhen_vaultImplTypeMismatch() public {
        vm.expectRevert(YieldVaultFactory.ImplementationTypeMismatch.selector);
        vm.prank(owner);
        new YieldVaultFactory(address(whitelistedImplementation), address(whitelistedImplementation), owner);
    }

    function test_constructor_revertWhen_whitelistedImplTypeMismatch() public {
        vm.expectRevert(YieldVaultFactory.ImplementationTypeMismatch.selector);
        vm.prank(owner);
        new YieldVaultFactory(address(implementation), address(implementation), owner);
    }

    function test_vaultType_matchesFactoryTypes() public view {
        assertEq(implementation.vaultType(), factory.YIELD_VAULT());
        assertEq(whitelistedImplementation.vaultType(), factory.WHITELISTED_YIELD_VAULT());
    }
}
