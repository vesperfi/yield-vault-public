// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {OwnableUpgradeable as Ownable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {YieldVault} from "src/YieldVault.sol";

import {YieldVaultTestBase} from "test/YieldVaultTestBase.t.sol";
import {Constants} from "test/helpers/Constants.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

contract YieldVault_MaxDebt_Test is YieldVaultTestBase {
    address keeper = makeAddr("keeper");
    address maintainer = makeAddr("maintainer");
    address strategy3 = makeAddr("strategy3");
    uint256 constant UNCAPPED = type(uint256).max;
    // keccak256(abi.encode(uint256(keccak256("vault.storage.YieldVault")) - 1)) & ~bytes32(uint256(0xff))
    uint256 constant VAULT_STORAGE = 0xea9b954cc57c3e4e2cc61f2841492d7ea35a35ae7a8ac017d9e469b796800500;
    uint256 constant STRATEGY_CONFIG_FIELD = 13;

    function setUp() public override {
        super.setUp();
        vault.addKeeper(keeper);
        vault.addMaintainer(maintainer);
    }

    function _deposit(uint256 assets_) internal {
        deal(address(asset), alice, assets_);
        vm.startPrank(alice);
        asset.approve(address(vault), assets_);
        vault.deposit(assets_, alice);
        vm.stopPrank();
    }

    /// @dev State of a strategy on a 1.0.0 proxy right after the upgrade: the maxDebt slot was never written.
    function _simulateUpgradedFrom1_0(address strategy_) internal {
        uint256 _slot = uint256(keccak256(abi.encode(strategy_, VAULT_STORAGE + STRATEGY_CONFIG_FIELD)));
        vm.store(address(vault), bytes32(_slot + 5), bytes32(0));
        assertEq(vault.getStrategyConfig(strategy_).maxDebt, 0);
    }

    function _rebalance(address strategy_) internal {
        vm.prank(strategy_);
        vault.reportEarning(0, 0, 0);
    }

    /*/////////////////////////////////////////////////////////////
                            Allocation
    /////////////////////////////////////////////////////////////*/

    function test_maxDebt_defaultIsUncapped() public {
        vault.addStrategy(strategy, debtRatio);
        assertEq(vault.getStrategyConfig(strategy).maxDebt, UNCAPPED);

        _deposit(100 * assetUnit);
        _rebalance(strategy);

        assertEq(vault.totalDebtOf(strategy), (100 * assetUnit * debtRatio) / Constants.MAX_BPS);
    }

    function test_maxDebt_capsCreditLine() public {
        vault.addStrategy(strategy, debtRatio); // 90%
        vault.updateMaxDebt(strategy, 20 * assetUnit);
        _deposit(100 * assetUnit);

        assertEq(vault.creditLimit(strategy), 20 * assetUnit);
        _rebalance(strategy);

        assertEq(vault.totalDebtOf(strategy), 20 * assetUnit);
        assertEq(vault.creditLimit(strategy), 0);
        assertEq(vault.excessDebt(strategy), 0);
        assertEq(asset.balanceOf(address(vault)), 80 * assetUnit); // overflow stays idle
    }

    /// A 50% / cap 2M, B 30% / uncapped, C 20% / cap 3M, 10M total -> A 2M, B 3M, C 2M, 3M idle.
    function test_maxDebt_allocationAcrossStrategies() public {
        uint256 _m = 1_000_000 * assetUnit;
        vault.addStrategy(strategy, 5_000);
        vault.addStrategy(strategy2, 3_000);
        vault.addStrategy(strategy3, 2_000);
        vault.updateMaxDebt(strategy, 2 * _m);
        vault.updateMaxDebt(strategy3, 3 * _m);
        _deposit(10 * _m);

        _rebalance(strategy3);
        _rebalance(strategy2);
        _rebalance(strategy);

        assertEq(vault.totalDebtOf(strategy), 2 * _m);
        assertEq(vault.totalDebtOf(strategy2), 3 * _m);
        assertEq(vault.totalDebtOf(strategy3), 2 * _m);
        assertEq(asset.balanceOf(address(vault)), 3 * _m);
        assertEq(vault.totalAssets(), 10 * _m);
    }

    function test_maxDebt_loweredBelowDebt_repaidOnRebalance() public {
        vault.addStrategy(strategy, debtRatio);
        _deposit(100 * assetUnit);
        _rebalance(strategy);
        assertEq(vault.totalDebtOf(strategy), 90 * assetUnit);

        vm.prank(keeper);
        vault.updateMaxDebt(strategy, 50 * assetUnit);
        assertEq(vault.excessDebt(strategy), 40 * assetUnit);
        assertEq(vault.creditLimit(strategy), 0);

        vm.startPrank(strategy);
        asset.approve(address(vault), 40 * assetUnit);
        vault.reportEarning(0, 0, 40 * assetUnit);
        vm.stopPrank();

        assertEq(vault.totalDebtOf(strategy), 50 * assetUnit);
        assertEq(vault.excessDebt(strategy), 0);
        assertEq(asset.balanceOf(address(vault)), 50 * assetUnit);
    }

    function test_maxDebt_removeStrategyResetsCap() public {
        vault.addStrategy(strategy, debtRatio);
        vault.updateMaxDebt(strategy, 20 * assetUnit);
        vault.removeStrategy(strategy);
        vault.addStrategy(strategy, debtRatio);
        assertEq(vault.getStrategyConfig(strategy).maxDebt, UNCAPPED);
    }

    function test_maxDebt_keeperCanZeroInEmergency() public {
        vault.addStrategy(strategy, debtRatio);
        _deposit(100 * assetUnit);
        _rebalance(strategy);

        vm.prank(keeper);
        vault.updateMaxDebt(strategy, 0);

        assertEq(vault.excessDebt(strategy), 90 * assetUnit);
        assertEq(vault.creditLimit(strategy), 0);
    }

    /*/////////////////////////////////////////////////////////////
                            Loss (HEM-25)
    /////////////////////////////////////////////////////////////*/

    /// 10M total, 5% ratio -> ratio limit 500k; cap 300k binds.
    function _setUpCapBound() internal returns (uint256 _k) {
        _k = 1_000 * assetUnit;
        vault.addStrategy(strategy, 500);
        vault.updateMaxDebt(strategy, 300 * _k);
        _deposit(10_000 * _k);
        _rebalance(strategy);
        assertEq(vault.totalDebtOf(strategy), 300 * _k);
    }

    function _reportLoss(address strategy_, uint256 loss_) internal {
        vm.prank(strategy_);
        vault.reportEarning(0, loss_, 0);
    }

    function test_loss_atCap_reducesMaxDebtAndDoesNotRefill() public {
        uint256 _k = _setUpCapBound();

        vm.expectEmit(true, false, false, true, address(vault));
        emit YieldVault.UpdatedStrategyMaxDebt(strategy, 300 * _k, 200 * _k);
        _reportLoss(strategy, 100 * _k);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 200 * _k);
        assertEq(vault.totalDebtOf(strategy), 200 * _k);
        assertEq(vault.creditLimit(strategy), 0);
        assertEq(vault.excessDebt(strategy), 0);
        assertEq(asset.balanceOf(address(vault)), 9_700 * _k);
    }

    function test_loss_belowCap_keepsRemainingRoom() public {
        uint256 _k = _setUpCapBound();
        vm.startPrank(strategy);
        asset.approve(address(vault), 50 * _k);
        vault.repayDebt(50 * _k);
        vm.stopPrank();

        _reportLoss(strategy, 100 * _k);

        // the 50k of room the strategy had before the loss is still there, the loss is not
        assertEq(vault.getStrategyConfig(strategy).maxDebt, 200 * _k);
        assertEq(vault.totalDebtOf(strategy), 200 * _k);
        assertEq(vault.creditLimit(strategy), 0);
    }

    function test_loss_aboveCap_lossWithinExcessKeepsMaxDebt() public {
        uint256 _k = 1_000 * assetUnit;
        vault.addStrategy(strategy, 500);
        _deposit(10_000 * _k);
        _rebalance(strategy);
        vm.prank(keeper);
        vault.updateMaxDebt(strategy, 300 * _k);

        vm.prank(strategy);
        vault.reportLoss(100 * _k);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 300 * _k);
        assertEq(vault.totalDebtOf(strategy), 400 * _k);
        assertEq(vault.excessDebt(strategy), 100 * _k);
    }

    function test_loss_aboveCap_lossCrossingCapCutsMaxDebtToDebt() public {
        uint256 _k = 1_000 * assetUnit;
        vault.addStrategy(strategy, 500);
        _deposit(10_000 * _k);
        _rebalance(strategy);
        vm.prank(keeper);
        vault.updateMaxDebt(strategy, 300 * _k);

        _reportLoss(strategy, 250 * _k);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 250 * _k);
        assertEq(vault.totalDebtOf(strategy), 250 * _k);
        assertEq(vault.creditLimit(strategy), 0);
        // the debtRatio cut now makes the ratio limit (237.9k) bind below the new cap
        uint256 _ratioLimit = (vault.getStrategyConfig(strategy).debtRatio * vault.totalAssets()) / Constants.MAX_BPS;
        assertEq(vault.excessDebt(strategy), 250 * _k - _ratioLimit);
    }

    function test_loss_ratioBoundWithFiniteCap_keepsMaxDebt() public {
        uint256 _k = 1_000 * assetUnit;
        vault.addStrategy(strategy, 500);
        vault.updateMaxDebt(strategy, 600 * _k);
        _deposit(10_000 * _k);
        _rebalance(strategy);
        assertEq(vault.totalDebtOf(strategy), 500 * _k);

        _reportLoss(strategy, 100 * _k);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 600 * _k);
        assertLt(vault.totalDebtOf(strategy), 500 * _k);
    }

    function test_loss_uncapped_keepsMaxDebt() public {
        vault.addStrategy(strategy, debtRatio);
        _deposit(100 * assetUnit);
        _rebalance(strategy);

        _reportLoss(strategy, 5 * assetUnit);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, UNCAPPED);
    }

    function test_loss_repeated_cutsMaxDebtEachTime() public {
        uint256 _k = _setUpCapBound();

        _reportLoss(strategy, 50 * _k);
        _reportLoss(strategy, 50 * _k);
        _rebalance(strategy);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 200 * _k);
        assertEq(vault.totalDebtOf(strategy), 200 * _k);
        assertEq(vault.creditLimit(strategy), 0);
    }

    /// An upgraded strategy reads maxDebt 0: all debt is excess, and a loss must not underflow the cap.
    function test_loss_zeroCap_keepsMaxDebtAtZero() public {
        vault.addStrategy(strategy, debtRatio);
        _deposit(100 * assetUnit);
        _rebalance(strategy);
        _simulateUpgradedFrom1_0(strategy);

        vm.prank(strategy);
        vault.reportLoss(5 * assetUnit);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 0);
        assertEq(vault.excessDebt(strategy), 85 * assetUnit);
    }

    /*/////////////////////////////////////////////////////////////
                            Access control
    /////////////////////////////////////////////////////////////*/

    function test_updateMaxDebt_ownerCanRaiseAndRemove() public {
        vault.addStrategy(strategy, debtRatio);
        vault.updateMaxDebt(strategy, 10 * assetUnit);
        vault.updateMaxDebt(strategy, 20 * assetUnit);
        assertEq(vault.getStrategyConfig(strategy).maxDebt, 20 * assetUnit);
        vault.updateMaxDebt(strategy, UNCAPPED);
        assertEq(vault.getStrategyConfig(strategy).maxDebt, UNCAPPED);
    }

    function test_updateMaxDebt_keeperAndMaintainerCanLower() public {
        vault.addStrategy(strategy, debtRatio);

        vm.prank(keeper);
        vault.updateMaxDebt(strategy, 20 * assetUnit);
        vm.prank(maintainer);
        vault.updateMaxDebt(strategy, 10 * assetUnit);

        assertEq(vault.getStrategyConfig(strategy).maxDebt, 10 * assetUnit);
    }

    function test_updateMaxDebt_revertWhen_keeperOrMaintainerRaises() public {
        vault.addStrategy(strategy, debtRatio);
        vault.updateMaxDebt(strategy, 10 * assetUnit);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        vm.prank(keeper);
        vault.updateMaxDebt(strategy, 20 * assetUnit);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, maintainer));
        vm.prank(maintainer);
        vault.updateMaxDebt(strategy, 20 * assetUnit);
    }

    function test_updateMaxDebt_revertWhen_keeperRemovesCap() public {
        vault.addStrategy(strategy, debtRatio);
        vault.updateMaxDebt(strategy, 10 * assetUnit);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        vm.prank(keeper);
        vault.updateMaxDebt(strategy, UNCAPPED);
    }

    function test_updateMaxDebt_revertWhen_callerHasNoRoleAndLowers() public {
        vault.addStrategy(strategy, debtRatio);

        vm.expectRevert(YieldVault.CallerIsNotKeeper.selector);
        vm.prank(alice);
        vault.updateMaxDebt(strategy, 10 * assetUnit);
    }

    function test_updateMaxDebt_revertWhen_strategyIsNotActive() public {
        vm.expectRevert(YieldVault.StrategyIsNotActive.selector);
        vault.updateMaxDebt(strategy, 10 * assetUnit);
    }

    function test_updateMaxDebt_emitsEvent() public {
        vault.addStrategy(strategy, debtRatio);
        vm.expectEmit(true, false, false, true, address(vault));
        emit YieldVault.UpdatedStrategyMaxDebt(strategy, UNCAPPED, 10 * assetUnit);
        vault.updateMaxDebt(strategy, 10 * assetUnit);
    }

    /*/////////////////////////////////////////////////////////////
                        Migration (1.0.0 proxies)
    /////////////////////////////////////////////////////////////*/

    /// Upgraded strategies read maxDebt 0 until the owner raises them, i.e. all debt is excess.
    function test_upgradedFrom1_0_readsZeroUntilOwnerRaises() public {
        vault.addStrategy(strategy, debtRatio);
        _deposit(100 * assetUnit);
        _rebalance(strategy);
        _simulateUpgradedFrom1_0(strategy);

        assertEq(vault.excessDebt(strategy), 90 * assetUnit);
        assertEq(vault.creditLimit(strategy), 0);

        vault.updateMaxDebt(strategy, UNCAPPED); // owner, same tx as the upgrade
        assertEq(vault.excessDebt(strategy), 0);
        _deposit(10 * assetUnit);
        assertEq(vault.creditLimit(strategy), 9 * assetUnit);
    }

    function test_upgradedFrom1_0_revertWhen_keeperRaises() public {
        vault.addStrategy(strategy, debtRatio);
        _simulateUpgradedFrom1_0(strategy);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        vm.prank(keeper);
        vault.updateMaxDebt(strategy, UNCAPPED);
    }

    function test_initialize_revertWhen_calledAgain() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(alice);
        vault.initialize("x", "x", address(asset), alice);
    }
}
