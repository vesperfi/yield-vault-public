// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {console} from "forge-std/Test.sol";
import {WhitelistedYieldVault} from "src/WhitelistedYieldVault.sol";
import {YieldVault} from "src/YieldVault.sol";
import {PausableUpgradeable as Pausable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ShutdownableUpgradeable as Shutdownable} from "src/ShutdownableUpgradeable.sol";
import {YieldVaultTestBase} from "test/YieldVaultTestBase.t.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {Constants} from "test/helpers/Constants.sol";

contract WhitelistedYieldVault_Test is YieldVaultTestBase {
    WhitelistedYieldVault private wVault;

    function setUp() public override {
        wVault = new WhitelistedYieldVault();
        asset = new MockERC20();
        assetUnit = 10 ** asset.decimals();
        vm.store(address(wVault), Constants.INITIALIZABLE_STORAGE, bytes32(uint256(0)));
        wVault.initialize("Whitelisted Vault", "wVault", address(asset), address(this));
    }

    function _whitelist(address user) internal {
        wVault.addToWhitelist(user);
    }

    function _deposit(address user, uint256 assets_) internal {
        deal(address(asset), user, assets_);
        vm.startPrank(user);
        asset.approve(address(wVault), assets_);
        wVault.deposit(assets_, user);
        vm.stopPrank();
    }

    function test_deposit_revertWhen_callerNotWhitelisted() public {
        vm.expectRevert(WhitelistedYieldVault.CallerIsNotWhitelisted.selector);
        wVault.deposit(1, address(this));
    }

    function test_deposit_success_callerWhitelisted() public {
        address receiver = makeAddr("receiver");
        _whitelist(alice);
        uint256 amount = 100 * assetUnit;
        deal(address(asset), alice, amount);
        vm.startPrank(alice);
        asset.approve(address(wVault), amount);
        wVault.deposit(amount, receiver);
        vm.stopPrank();
        assertEq(wVault.totalAssets(), amount);
        assertEq(wVault.balanceOf(receiver), _toShares(amount));
    }

    function test_mint_revertWhen_callerNotWhitelisted() public {
        vm.expectRevert(WhitelistedYieldVault.CallerIsNotWhitelisted.selector);
        wVault.mint(1, address(this));
    }

    function test_mint_success_callerWhitelisted() public {
        _whitelist(alice);
        uint256 shares = 40 ether;
        uint256 assetsRequired = _toAssets(shares);
        deal(address(asset), alice, assetsRequired);
        vm.startPrank(alice);
        asset.approve(address(wVault), assetsRequired);
        wVault.mint(shares, alice);
        vm.stopPrank();

        assertEq(wVault.balanceOf(alice), shares);
        assertEq(wVault.totalAssets(), assetsRequired);
    }

    function test_withdraw_revertWhen_ownerNotWhitelisted() public {
        _whitelist(alice);
        uint256 amount = 50 * assetUnit;
        _deposit(alice, amount);
        wVault.removeFromWhitelist(alice);

        vm.prank(alice);
        vm.expectRevert(WhitelistedYieldVault.CallerIsNotWhitelisted.selector);
        wVault.withdraw(amount, alice, alice);
    }

    function test_withdraw_success_ownerWhitelisted_callerNotWhitelisted() public {
        address caller = makeAddr("caller");
        _whitelist(alice);
        uint256 amount = 50 * assetUnit;
        _deposit(alice, amount);
        vm.prank(alice);
        wVault.approve(caller, type(uint256).max);
        // caller initiates withdraw on behalf of owner (owner whitelisted)
        vm.prank(caller);
        wVault.withdraw(amount, caller, alice);
        assertEq(asset.balanceOf(caller), amount);
    }

    function test_redeem_revertWhen_ownerNotWhitelisted() public {
        _whitelist(alice);
        uint256 amount = 20 * assetUnit;
        _deposit(alice, amount);
        uint256 shares = wVault.balanceOf(alice);
        wVault.removeFromWhitelist(alice);

        vm.expectRevert(WhitelistedYieldVault.CallerIsNotWhitelisted.selector);
        wVault.redeem(shares, alice, alice);
    }

    function test_redeem_success_ownerWhitelisted() public {
        address receiver = makeAddr("receiver");
        _whitelist(alice);
        uint256 amount = 30 * assetUnit;
        _deposit(alice, amount);
        uint256 shares = wVault.balanceOf(alice);

        vm.prank(alice);
        wVault.redeem(shares, receiver, alice);
        assertEq(asset.balanceOf(receiver), amount);
    }

    function test_maxWithdrawAndRedeem_ownerWhitelisted() public {
        _whitelist(alice);
        uint256 amount = 30 * assetUnit;
        _deposit(alice, amount);
        assertEq(wVault.maxWithdraw(alice), amount);
        assertEq(wVault.maxRedeem(alice), wVault.balanceOf(alice));
    }

    function test_maxWithdrawAndRedeem_ownerNotWhitelisted() public {
        _whitelist(alice);
        _deposit(alice, 30 * assetUnit);
        wVault.removeFromWhitelist(alice);
        assertEq(wVault.maxWithdraw(alice), 0);
        assertEq(wVault.maxRedeem(alice), 0);
    }

    function test_addToWhitelist_revertWhen_callerIsNotMaintainer() public {
        address notMaintainer = makeAddr("notMaintainer");
        vm.expectRevert(YieldVault.CallerIsNotMaintainer.selector);
        vm.prank(notMaintainer);
        wVault.addToWhitelist(notMaintainer);
    }

    function test_addToWhitelist_onlyMaintainer() public {
        address user = makeAddr("user");
        wVault.addToWhitelist(user);
        assertTrue(wVault.isWhitelisted(user));
    }

    function test_addToWhitelist_revertWhen_duplicate() public {
        address user = makeAddr("user");
        wVault.addToWhitelist(user);
        vm.expectRevert(YieldVault.AddInListFailed.selector);
        wVault.addToWhitelist(user);
    }

    function test_removeFromWhitelist_revertWhen_callerIsNotMaintainer() public {
        address notMaintainer = makeAddr("notMaintainer");
        vm.expectRevert(YieldVault.CallerIsNotMaintainer.selector);
        vm.prank(notMaintainer);
        wVault.removeFromWhitelist(notMaintainer);
    }

    function test_removeFromWhitelist_onlyMaintainer() public {
        address user = makeAddr("user");
        wVault.addToWhitelist(user);
        wVault.removeFromWhitelist(user);
        assertFalse(wVault.isWhitelisted(user));
    }

    function test_removeFromWhitelist_revertWhen_missing() public {
        address user = makeAddr("user");
        vm.expectRevert(YieldVault.RemoveFromListFailed.selector);
        wVault.removeFromWhitelist(user);
    }

    function test_deposit_revertWhen_pausedOrShutdown_stillAppliesWhitelist() public {
        _whitelist(alice);
        uint256 amount = 10 * assetUnit;
        asset.approve(address(wVault), amount);

        wVault.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(alice);
        wVault.deposit(amount, address(this));

        wVault.unpause();
        wVault.shutdown();
        vm.expectRevert(Shutdownable.EnforcedShutdown.selector);
        vm.prank(alice);
        wVault.deposit(amount, address(this));

        bytes32 value =
            keccak256(abi.encode(uint256(keccak256("vault.storage.WhitelistedYieldVault")) - 1)) &
                ~bytes32(uint256(0xff));
        console.logBytes32(value);

        bytes32 value2 =
            keccak256(abi.encode(uint256(keccak256("vault.storage.YieldVault")) - 1)) & ~bytes32(uint256(0xff));
        console.logBytes32(value2);
    }
}
