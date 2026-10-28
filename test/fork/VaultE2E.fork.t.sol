// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {OwnableUpgradeable as Ownable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {YieldVault} from "src/YieldVault.sol";
import {WhitelistedYieldVault} from "src/WhitelistedYieldVault.sol";

interface IStrategy {
    function keepers() external view returns (address[] memory);
}

/**
 * User and keeper flows on every live Ethereum vault (releases/ethereum, or VAULTS).
 *   Live: the vaults as deployed.
 *   Next: upgraded first with the same calls as `upgrade-vaults`, plus outcomes compared with Live.
 * Skipped unless FORK_NODE_URL (an archive node, for the pinned block) is set. Reruns hit Foundry's RPC cache:
 *   FORK_NODE_URL=<rpc> [FORK_BLOCK_NUMBER=<n>] [VAULTS=0x..,0x..] forge test --match-path test/fork/VaultE2E.fork.t.sol
 */
abstract contract VaultE2E is Test {
    using SafeERC20 for IERC20Metadata;

    string internal constant TARGET_VERSION = "1.3.0";
    string internal constant CHAIN = "ethereum";
    // Bump when vaults or strategies change; the first run at a new block refetches state (~1.5 min).
    uint256 internal constant FORK_BLOCK_NUMBER = 26_141_425;
    // vvhemiBTC: its strategy returns 1 sat short, so any withdraw above idle reverts (1.0.0 too). Pinned, not skipped.
    address internal constant SHORT_PULL_VAULT = 0x54b8a87c9f85Dd2515CaAE1fad2dd85199900076;

    address[] internal vaults;
    address internal user = makeAddr("user");

    function setUp() public virtual {
        string memory _rpc = vm.envOr("FORK_NODE_URL", string(""));
        if (bytes(_rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(_rpc, vm.envOr("FORK_BLOCK_NUMBER", FORK_BLOCK_NUMBER));
        require(block.chainid == 1, "FORK_NODE_URL must be Ethereum");
        vaults = vm.envOr("VAULTS", ",", new address[](0));
        if (vaults.length == 0) _loadReleaseVaults();
        require(vaults.length > 0, string.concat("no vaults in releases/", CHAIN, "; set VAULTS"));
    }

    /// @dev Live: nothing. Next: upgrade the vault.
    function _prepare(YieldVault vault_) internal virtual;

    function test_depositAndRedeem() public {
        for (uint256 i; i < vaults.length; i++) {
            uint256 _snap = vm.snapshotState();
            _prepare(YieldVault(vaults[i]));
            _depositAndRedeem(YieldVault(vaults[i]));
            vm.revertToState(_snap);
        }
    }

    function test_withdrawFromStrategies() public {
        uint256 _pulled;
        for (uint256 i; i < vaults.length; i++) {
            uint256 _snap = vm.snapshotState();
            _prepare(YieldVault(vaults[i]));
            if (_withdrawFromStrategies(YieldVault(vaults[i])) > 0) _pulled++;
            vm.revertToState(_snap);
        }
        assertGt(_pulled, 0, "no vault pulled from strategies");
    }

    /**
     * @dev A strategy left at maxDebt 0 can never borrow again, even with no debt today. Right after this run's
     * upgrade every strategy must be uncapped; on vaults already on 1.3.0 keepers may cap deliberately, so only 0 fails.
     */
    function test_strategiesUncapped() public {
        uint256 _checked;
        for (uint256 i; i < vaults.length; i++) {
            uint256 _snap = vm.snapshotState();
            YieldVault _vault = YieldVault(vaults[i]);
            bool _upgradedHere = !_isTarget(_vault);
            _prepare(_vault);
            if (_isTarget(_vault)) {
                _checked++;
                address[] memory _strategies = _vault.getStrategies();
                for (uint256 j; j < _strategies.length; j++) {
                    uint256 _maxDebt = _vault.getStrategyConfig(_strategies[j]).maxDebt;
                    string memory _name = string.concat(_vault.symbol(), ": maxDebt of ", vm.toString(_strategies[j]));
                    if (_upgradedHere) assertEq(_maxDebt, type(uint256).max, _name);
                    else assertGt(_maxDebt, 0, _name);
                }
            }
            vm.revertToState(_snap);
        }
        if (_checked == 0) vm.skip(true);
    }

    function test_rebalanceEveryStrategy() public {
        for (uint256 i; i < vaults.length; i++) {
            uint256 _snap = vm.snapshotState();
            _prepare(YieldVault(vaults[i]));
            _rebalanceAll(YieldVault(vaults[i]));
            vm.revertToState(_snap);
        }
    }

    function test_whitelistGatesDeposits() public {
        address _stranger = makeAddr("stranger");
        for (uint256 i; i < vaults.length; i++) {
            if (!_isWhitelisted(vaults[i])) continue;
            uint256 _snap = vm.snapshotState();
            YieldVault _vault = YieldVault(vaults[i]);
            _prepare(_vault);
            deal(_vault.asset(), _stranger, 1);
            vm.startPrank(_stranger);
            IERC20Metadata(_vault.asset()).forceApprove(address(_vault), 1);
            vm.expectRevert(WhitelistedYieldVault.CallerIsNotWhitelisted.selector);
            _vault.deposit(1, _stranger);
            vm.stopPrank();
            vm.revertToState(_snap);
        }
    }

    /// @return _assets What a fresh deposit of 1% of totalAssets redeems for.
    function _depositAndRedeem(YieldVault vault_) internal returns (uint256 _assets) {
        IERC20Metadata _asset = IERC20Metadata(vault_.asset());
        uint256 _amount = vault_.totalAssets() / 100 + 10 ** _asset.decimals();
        _allow(vault_);
        deal(address(_asset), user, _amount);
        vm.startPrank(user);
        _asset.forceApprove(address(vault_), _amount);
        uint256 _shares = vault_.deposit(_amount, user);
        _assets = vault_.redeem(_shares, user, user);
        vm.stopPrank();
        string memory _name = string.concat(vault_.symbol(), ": deposit/redeem round trip");
        assertLe(_assets, _amount, _name);
        // Up to one share's worth of rounding (2 wei on vvfrxUSD, where a share is worth more than 1 wei).
        assertApproxEqAbs(_assets, _amount, vault_.previewMint(1), _name);
    }

    /// @return _shares Shares burned to withdraw the idle balance plus 1% of strategy debt, 0 if not applicable.
    function _withdrawFromStrategies(YieldVault vault_) internal returns (uint256 _shares) {
        uint256 _debt = vault_.totalDebt();
        if (_debt == 0) return 0;
        uint256 _assets = IERC20Metadata(vault_.asset()).balanceOf(address(vault_)) + _debt / 100 + 1;
        _allow(vault_);
        // totalSupply left as is, so the share price matches live.
        deal(address(vault_), user, vault_.previewWithdraw(_assets));
        vm.prank(user);
        if (address(vault_) == SHORT_PULL_VAULT) {
            vm.expectPartialRevert(YieldVault.AssetsCanNotBeWithdrawn.selector);
            vault_.withdraw(_assets, user, user);
            return 0;
        }
        _shares = vault_.withdraw(_assets, user, user);
        assertLt(vault_.totalDebt(), _debt, string.concat(vault_.symbol(), ": withdraw pulled from strategies"));
    }

    /// @return _debts Each strategy's debt after its keeper's rebalance.
    function _rebalanceAll(YieldVault vault_) internal returns (uint256[] memory _debts) {
        address[] memory _strategies = vault_.getStrategies();
        _debts = new uint256[](_strategies.length);
        for (uint256 j; j < _strategies.length; j++) {
            vm.prank(IStrategy(_strategies[j]).keepers()[0]);
            (bool _ok, bytes memory _err) = _strategies[j].call(
                abi.encodeWithSignature("rebalance(uint256,uint256)", 0, type(uint256).max)
            );
            if (!_ok) console2.logBytes(_err);
            assertTrue(_ok, string.concat(vault_.symbol(), ": rebalance ", vm.toString(_strategies[j])));
            _debts[j] = vault_.totalDebtOf(_strategies[j]);
        }
    }

    function _allow(YieldVault vault_) internal {
        if (!_isWhitelisted(address(vault_))) return;
        vm.prank(vault_.owner());
        WhitelistedYieldVault(address(vault_)).addToWhitelist(user);
    }

    function _isWhitelisted(address vault_) internal view returns (bool) {
        try WhitelistedYieldVault(vault_).isWhitelisted(address(0)) {
            return true;
        } catch {
            return false;
        }
    }

    function _isTarget(YieldVault vault_) internal pure returns (bool) {
        return keccak256(bytes(vault_.version())) == keccak256(bytes(TARGET_VERSION));
    }

    function _loadReleaseVaults() internal {
        Vm.DirEntry[] memory _files = vm.readDir(string.concat("releases/", CHAIN));
        for (uint256 f; f < _files.length; f++) {
            string memory _json = vm.readFile(_files[f].path);
            for (uint256 i; ; i++) {
                string memory _key = string.concat(".vaults[", vm.toString(i), "].address");
                if (!vm.keyExistsJson(_json, _key)) break;
                address _vault = vm.parseJsonAddress(_json, _key);
                bool _seen;
                for (uint256 k; k < vaults.length; k++) {
                    if (vaults[k] == _vault) _seen = true;
                }
                if (!_seen) vaults.push(_vault);
            }
        }
    }
}

contract VaultE2E_Live_Fork_Test is VaultE2E {
    function _prepare(YieldVault) internal override {}
}

contract VaultE2E_Next_Fork_Test is VaultE2E {
    address internal vaultImpl;
    address internal whitelistedImpl;
    /// @dev Vaults `upgrade-vaults` leaves on 1.0.0, from the same releases/ethereum/skip.json.
    mapping(address => bool) internal skipped;

    function setUp() public override {
        super.setUp();
        vaultImpl = _implementation("YieldVault", address(new YieldVault()));
        whitelistedImpl = _implementation("WhitelistedYieldVault", address(new WhitelistedYieldVault()));
        string memory _path = string.concat("releases/", CHAIN, "/skip.json");
        if (!vm.exists(_path)) return;
        string memory _json = vm.readFile(_path);
        for (uint256 i; vm.keyExistsJson(_json, string.concat(".skip[", vm.toString(i), "]")); i++) {
            skipped[vm.parseJsonAddress(_json, string.concat(".skip[", vm.toString(i), "].address"))] = true;
        }
    }

    /// @dev Same calls as `upgrade-vaults`: one atomic call for 0-1 strategy, else the Safe batch's call list.
    function _prepare(YieldVault vault_) internal override {
        if (_isTarget(vault_) || _isSkipped(address(vault_))) return;
        address _impl = _isWhitelisted(address(vault_)) ? whitelistedImpl : vaultImpl;
        address[] memory _strategies = vault_.getStrategies();
        vm.startPrank(vault_.owner());
        if (_strategies.length <= 1) {
            bytes memory _uncap =
                _strategies.length == 1
                    ? abi.encodeCall(YieldVault.updateMaxDebt, (_strategies[0], type(uint256).max))
                    : bytes("");
            vault_.upgradeToAndCall(_impl, _uncap);
        } else {
            vault_.upgradeToAndCall(_impl, "");
            for (uint256 j; j < _strategies.length; j++) {
                vault_.updateMaxDebt(_strategies[j], type(uint256).max);
            }
        }
        vm.stopPrank();
        assertTrue(_isTarget(vault_), "upgraded");
    }

    /// @dev Only flows the 1.3.0 audit fixes leave alone (fee cap, full-loss and reportEarning fixes change others).
    function test_sameOutcomesAsLive() public {
        uint256 _compared;
        for (uint256 i; i < vaults.length; i++) {
            YieldVault _vault = YieldVault(vaults[i]);
            if (_isTarget(_vault) || _isSkipped(address(_vault))) continue;
            _compared++;
            uint256 _snap = vm.snapshotState();
            uint256[] memory _excess = _excessDebts(_vault);
            (uint256 _round, uint256 _pulled, uint256[] memory _debts) = _outcomes(_vault);
            vm.revertToState(_snap);
            _prepare(_vault);
            uint256[] memory _excessNext = _excessDebts(_vault);
            (uint256 _roundNext, uint256 _pulledNext, uint256[] memory _debtsNext) = _outcomes(_vault);
            vm.revertToState(_snap);

            string memory _name = _vault.symbol();
            assertEq(_excessNext, _excess, string.concat(_name, ": excessDebt changed by the upgrade"));
            assertEq(_roundNext, _round, string.concat(_name, ": deposit/redeem"));
            assertEq(_pulledNext, _pulled, string.concat(_name, ": withdraw from strategies"));
            assertEq(_debtsNext, _debts, string.concat(_name, ": debts after rebalance"));
        }
        if (_compared == 0) vm.skip(true);
    }

    /// @dev UUPS can brick itself: the owner must still be able to upgrade, nobody else, and the impl stays sealed.
    function test_stillUpgradeable() public {
        for (uint256 i; i < vaults.length; i++) {
            uint256 _snap = vm.snapshotState();
            YieldVault _vault = YieldVault(vaults[i]);
            _prepare(_vault);
            // The vault's actual implementation, which may predate this run.
            address _impl = _implementationOf(_vault);
            address _asset = _vault.asset();
            vm.expectRevert(Initializable.InvalidInitialization.selector);
            YieldVault(_impl).initialize("x", "x", _asset, address(this));

            address _again =
                _isWhitelisted(address(_vault)) ? address(new WhitelistedYieldVault()) : address(new YieldVault());
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
            _vault.upgradeToAndCall(_again, "");
            vm.prank(_vault.owner());
            _vault.upgradeToAndCall(_again, "");
            assertEq(_implementationOf(_vault), _again, string.concat(_vault.symbol(), ": upgradeable again"));
            vm.revertToState(_snap);
        }
    }

    function _implementationOf(YieldVault vault_) internal view returns (address) {
        return address(uint160(uint256(vm.load(address(vault_), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _isSkipped(address vault_) internal view returns (bool) {
        return skipped[vault_];
    }

    function _excessDebts(YieldVault vault_) internal view returns (uint256[] memory _excess) {
        address[] memory _strategies = vault_.getStrategies();
        _excess = new uint256[](_strategies.length);
        for (uint256 j; j < _strategies.length; j++) {
            _excess[j] = vault_.excessDebt(_strategies[j]);
        }
    }

    function _outcomes(YieldVault vault_) internal returns (uint256 _round, uint256 _pulled, uint256[] memory _debts) {
        uint256 _snap = vm.snapshotState();
        _round = _depositAndRedeem(vault_);
        vm.revertToState(_snap);
        _pulled = _withdrawFromStrategies(vault_);
        vm.revertToState(_snap);
        _debts = _rebalanceAll(vault_);
    }

    /// @dev The 1.3.0 implementation from deployments/ethereum when it exists at the fork block, else `fresh_`.
    function _implementation(string memory contract_, address fresh_) internal view returns (address) {
        string memory _path = string.concat("deployments/", CHAIN, "/", contract_, "_Implementation.json");
        address _impl = vm.exists(_path) ? vm.parseJsonAddress(vm.readFile(_path), ".address") : address(0);
        if (
            _impl.code.length > 0 &&
            _isTarget(YieldVault(_impl)) &&
            YieldVault(_impl).vaultType() == keccak256(bytes(contract_))
        ) {
            console2.log(contract_, "deployed implementation", _impl);
            return _impl;
        }
        console2.log(contract_, "fresh implementation (none deployed at this block)");
        return fresh_;
    }
}
