// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {YieldVault} from "src/YieldVault.sol";
import {WhitelistedYieldVault} from "src/WhitelistedYieldVault.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

/// @dev StrategyConfig as returned by the deployed 1.0.0 implementation (5 fields).
interface IYieldVaultV1_0 {
    struct StrategyConfigV1_0 {
        bool active;
        uint256 totalDebt;
        uint256 totalLoss;
        uint256 totalProfit;
        uint256 debtRatio;
    }

    function getStrategyConfig(address strategy_) external view returns (StrategyConfigV1_0 memory);
}

/**
 * Upgrades every live Ethereum 1.0.0 vault proxy to the current implementation on a mainnet fork and
 * proves that appending `maxDebt` to StrategyConfig leaves all existing state untouched.
 * Skipped unless FORK_NODE_URL is set: FORK_NODE_URL=<rpc> forge test --match-path test/fork/MaxDebtUpgrade.fork.t.sol
 */
contract MaxDebtUpgrade_Fork_Test is Test {
    // keccak256(abi.encode(uint256(keccak256("vault.storage.YieldVault")) - 1)) & ~bytes32(uint256(0xff))
    uint256 constant VAULT_STORAGE = 0xea9b954cc57c3e4e2cc61f2841492d7ea35a35ae7a8ac017d9e469b796800500;
    // VaultStorage field index of `_strategyConfig` (each EnumerableSet.AddressSet takes 2 slots)
    uint256 constant STRATEGY_CONFIG_FIELD = 13;

    address[8] vaults = [
        0x3aEd4dd0b5ba616156Fa352274670c18D2Ec2A81, // Vesper Whitelisted Vault USDC
        0x025a05f1967521806BB4c8a10Ba4b8c00A794F65, // Vesper Whitelisted Vault ETH
        0xe3DA4B83C9dd4c4D185ecE42077462b3F35c454a, // Vetro Vault USDC
        0x6d134cAAD0CA29Cd6ea145f6C0DC766076690547, // Vetro Vault USDT
        0xBd44B65cE2b7c736724E0AE7e008CE3Fb00697d8, // Vetro Vault frxUSD
        0x30c410D92e54B2b492D725D6CEBed98891817C91, // Vetro Vault WBTC
        0xD954d72D885f8409bCBe3f15ad2fc3EcA4a5Ba33, // Vetro Vault cbBTC
        0x54b8a87c9f85Dd2515CaAE1fad2dd85199900076 // Vetro Vault hemiBTC
    ];

    struct VaultState {
        address owner;
        uint256 totalAssets;
        uint256 totalSupply;
        uint256 totalDebt;
        uint256 totalDebtRatio;
        uint256 performanceFee;
        uint256 pricePerShare;
        address[] strategies;
        address[] withdrawQueue;
        address[] keepers;
        address[] maintainers;
        address[] whitelist;
    }

    function setUp() public {
        string memory _rpc = vm.envOr("FORK_NODE_URL", string(""));
        if (bytes(_rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(_rpc);
    }

    function _configSlot(address strategy_) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(strategy_, VAULT_STORAGE + STRATEGY_CONFIG_FIELD)));
    }

    function _snapshot(YieldVault vault_) internal view returns (VaultState memory _s) {
        _s.owner = vault_.owner();
        _s.totalAssets = vault_.totalAssets();
        _s.totalSupply = vault_.totalSupply();
        _s.totalDebt = vault_.totalDebt();
        _s.totalDebtRatio = vault_.totalDebtRatio();
        _s.performanceFee = vault_.performanceFee();
        _s.pricePerShare = vault_.pricePerShare();
        _s.strategies = vault_.getStrategies();
        _s.withdrawQueue = vault_.getWithdrawQueue();
        _s.keepers = vault_.keepers();
        _s.maintainers = vault_.maintainers();
        _s.whitelist = WhitelistedYieldVault(address(vault_)).whitelist();
    }

    function _assertSameState(VaultState memory a_, VaultState memory b_) internal pure {
        assertEq(a_.owner, b_.owner, "owner");
        assertEq(a_.totalAssets, b_.totalAssets, "totalAssets");
        assertEq(a_.totalSupply, b_.totalSupply, "totalSupply");
        assertEq(a_.totalDebt, b_.totalDebt, "totalDebt");
        assertEq(a_.totalDebtRatio, b_.totalDebtRatio, "totalDebtRatio");
        assertEq(a_.performanceFee, b_.performanceFee, "performanceFee");
        assertEq(a_.pricePerShare, b_.pricePerShare, "pricePerShare");
        assertEq(a_.strategies, b_.strategies, "strategies");
        assertEq(a_.withdrawQueue, b_.withdrawQueue, "withdrawQueue");
        assertEq(a_.keepers, b_.keepers, "keepers");
        assertEq(a_.maintainers, b_.maintainers, "maintainers");
        assertEq(a_.whitelist, b_.whitelist, "whitelist");
    }

    struct StrategySnapshot {
        IYieldVaultV1_0.StrategyConfigV1_0 config;
        uint256 creditLimit;
        uint256 excessDebt;
    }

    /// @dev Snapshot every strategy on the live 1.0.0 proxy and prove our slot math matches its layout.
    function _snapshotStrategies(
        YieldVault vault_,
        address[] memory strategies_
    ) internal view returns (StrategySnapshot[] memory _s) {
        _s = new StrategySnapshot[](strategies_.length);
        for (uint256 j; j < strategies_.length; j++) {
            address _strategy = strategies_[j];
            _s[j].config = IYieldVaultV1_0(address(vault_)).getStrategyConfig(_strategy);
            _s[j].creditLimit = vault_.creditLimit(_strategy);
            _s[j].excessDebt = vault_.excessDebt(_strategy);

            // slot+1 is totalDebt, slot+4 is debtRatio in the live layout.
            uint256 _slot = _configSlot(_strategy);
            assertEq(uint256(vm.load(address(vault_), bytes32(_slot + 1))), _s[j].config.totalDebt, "slot+1");
            assertEq(uint256(vm.load(address(vault_), bytes32(_slot + 4))), _s[j].config.debtRatio, "slot+4");
            // The slot the new `maxDebt` field occupies has never been written.
            assertEq(vm.load(address(vault_), bytes32(_slot + 5)), bytes32(0), "maxDebt slot not empty");
        }
    }

    function _assertSameStrategies(
        YieldVault vault_,
        address[] memory strategies_,
        StrategySnapshot[] memory before_,
        uint256 expectedMaxDebt_
    ) internal view {
        for (uint256 j; j < strategies_.length; j++) {
            address _strategy = strategies_[j];
            YieldVault.StrategyConfig memory _after = vault_.getStrategyConfig(_strategy);
            assertEq(_after.active, before_[j].config.active, "active");
            assertEq(_after.totalDebt, before_[j].config.totalDebt, "totalDebt");
            assertEq(_after.totalLoss, before_[j].config.totalLoss, "totalLoss");
            assertEq(_after.totalProfit, before_[j].config.totalProfit, "totalProfit");
            assertEq(_after.debtRatio, before_[j].config.debtRatio, "debtRatio");
            assertEq(_after.maxDebt, expectedMaxDebt_, "maxDebt");
            // Allocation math unchanged: uncapped after migration, cap ignored before it.
            assertEq(vault_.creditLimit(_strategy), before_[j].creditLimit, "creditLimit");
            assertEq(vault_.excessDebt(_strategy), before_[j].excessDebt, "excessDebt");
            // Callers still decoding the old 5-field tuple keep working.
            assertEq(
                IYieldVaultV1_0(address(vault_)).getStrategyConfig(_strategy).debtRatio,
                before_[j].config.debtRatio,
                "legacy decode"
            );
        }
    }

    /// Release path, one Safe MultiSend: upgradeToAndCall(newImpl, "") + updateMaxDebt(s, max) for every strategy.
    function _upgradeAndRaiseCaps(
        YieldVault vault_,
        address newImpl_,
        address owner_,
        address[] memory strategies_
    ) internal {
        vm.startPrank(owner_);
        vault_.upgradeToAndCall(newImpl_, "");
        for (uint256 j; j < strategies_.length; j++) {
            vault_.updateMaxDebt(strategies_[j], type(uint256).max);
        }
        vm.stopPrank();
    }

    function test_upgradeAndRaiseCaps_preservesStorage() public {
        address _newImpl = address(new WhitelistedYieldVault());

        for (uint256 i; i < vaults.length; i++) {
            YieldVault _vault = YieldVault(vaults[i]);
            VaultState memory _before = _snapshot(_vault);
            assertGt(_before.strategies.length, 0, "vault has no strategies");
            StrategySnapshot[] memory _strategiesBefore = _snapshotStrategies(_vault, _before.strategies);

            _upgradeAndRaiseCaps(_vault, _newImpl, _before.owner, _before.strategies);

            _assertSameState(_before, _snapshot(_vault));
            _assertSameStrategies(_vault, _before.strategies, _strategiesBefore, type(uint256).max);

            // An upgraded vault must not be re-initializable by anyone.
            vm.expectRevert(Initializable.InvalidInitialization.selector);
            vm.prank(makeAddr("attacker"));
            _vault.initialize("x", "x", address(1), makeAddr("attacker"));

            // Setting a cap writes only the new slot and leaves the rest of the strategy untouched.
            address _first = _before.strategies[0];
            vm.prank(_before.owner);
            _vault.updateMaxDebt(_first, 0);
            YieldVault.StrategyConfig memory _capped = _vault.getStrategyConfig(_first);
            assertEq(_capped.maxDebt, 0);
            assertEq(_capped.totalDebt, _strategiesBefore[0].config.totalDebt);
            assertEq(_capped.debtRatio, _strategiesBefore[0].config.debtRatio);
            assertEq(uint256(vm.load(address(_vault), bytes32(_configSlot(_first) + 5))), 0);
            assertEq(_vault.excessDebt(_first), _capped.totalDebt, "zero cap -> all debt is excess");
        }
    }

    /// Documents the operational risk: upgrading without raising caps in the same transaction
    /// leaves every existing strategy at maxDebt 0, so all its debt becomes excess on the next rebalance.
    function test_upgradeWithoutRaisingCaps_allDebtBecomesExcess() public {
        address _newImpl = address(new WhitelistedYieldVault());

        for (uint256 i; i < vaults.length; i++) {
            YieldVault _vault = YieldVault(vaults[i]);
            VaultState memory _before = _snapshot(_vault);

            vm.prank(_before.owner);
            _vault.upgradeToAndCall(_newImpl, "");

            _assertSameState(_before, _snapshot(_vault));
            for (uint256 j; j < _before.strategies.length; j++) {
                address _strategy = _before.strategies[j];
                assertEq(_vault.getStrategyConfig(_strategy).maxDebt, 0, "maxDebt");
                assertEq(_vault.excessDebt(_strategy), _vault.totalDebtOf(_strategy), "all debt is excess");
                assertEq(_vault.creditLimit(_strategy), 0, "no credit");
            }
        }
    }
}
