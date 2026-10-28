// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {ERC20Upgradeable as ERC20} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {ERC20PermitUpgradeable as ERC20Permit} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {ERC4626Upgradeable as ERC4626} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {Ownable2StepUpgradeable as Ownable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import {IStrategy} from "./interfaces/IStrategy.sol";
import {IVaultRewards} from "./interfaces/IVaultRewards.sol";
import {ShutdownableUpgradeable as Shutdownable} from "./ShutdownableUpgradeable.sol";

contract YieldVault is ERC4626, ERC20Permit, Ownable, Shutdownable, UUPSUpgradeable {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    uint256 internal constant MAX_BPS = 10_000;
    uint256 internal constant MAX_PERFORMANCE_FEE = 2_000; // 20%
    uint256 internal constant ONE_YEAR = 365.25 days;
    // A single loss of at least this share of totalAssets pauses deposits so new shares can't dilute holders' recovery.
    uint256 internal constant SEVERE_LOSS_BPS = 1_000; // 10%

    error AddInListFailed();
    error AddressIsNull();
    error AmountIsBelowDepositLimit();
    error ArrayLengthMismatch();
    error AssetsCanNotBeWithdrawn(uint256 maxWithdrawable);
    error CallerIsNotKeeper();
    error CallerIsNotMaintainer();
    error DuplicateStrategyInQueue();
    error FromTokenCannotBeAsset();
    error IncorrectPayback(uint256 actual, uint256 expected);
    error InputIsHigherThanMaxLimit();
    error InsufficientBalance();
    error InvalidDebtRatio();
    error MinimumDepositLimitCannotBeZero();
    error LossTooHigh();
    error ProfitAndLossCannotBeReportedTogether();
    error RemoveFromListFailed();
    error RepayAmountExceedsDebt(uint256 actual, uint256 expected);
    error StrategyIsActive();
    error StrategyIsNotActive();
    error TotalDebtShouldBeZero();
    error ZeroAssets();
    error ZeroShares();
    error DecimalsIsGreaterThan18();

    event EarningReported(
        address indexed strategy,
        uint256 profit,
        uint256 loss,
        uint256 payback,
        uint256 strategyDebt,
        uint256 vaultDebt,
        uint256 creditLine
    );
    event LossReported(address indexed strategy, uint256 loss);
    event StrategyAdded(address indexed strategy, uint256 debtRatio, uint256 totalDebtRatio);
    event StrategyRemoved(address indexed strategy, uint256 debtRatio, uint256 totalDebtRatio);
    event PerformanceFeePaid(address indexed strategy, uint256 strategyDebt, uint256 profit, uint256 fee);
    event UpdatedMinimumDepositLimit(uint256 oldDepositLimit, uint256 newDepositLimit);
    event UpdatedVaultRewards(address indexed previousVaultRewards, address indexed newVaultRewards);
    event UpdatedStrategyDebtRatio(
        address indexed strategy,
        uint256 oldDebtRatio,
        uint256 newDebtRatio,
        uint256 totalDebtRatio
    );
    event UpdatedStrategyMaxDebt(address indexed strategy, uint256 oldMaxDebt, uint256 newMaxDebt);
    event UpdatedPerformanceFee(uint256 oldPerformanceFee, uint256 newPerformanceFee);
    event UpdatedWithdrawQueue();
    event KeeperAdded(address indexed keeper);
    event KeeperRemoved(address indexed keeper);
    event MaintainerAdded(address indexed maintainer);
    event MaintainerRemoved(address indexed maintainer);
    event StrategyDebtRepaid(address indexed strategy, uint256 amount);
    event Swept(address indexed token, address indexed to, uint256 amount);

    /*/////////////////////////////////////////////////////////////
                                Storage
    /////////////////////////////////////////////////////////////*/
    struct StrategyConfig {
        bool active;
        uint256 totalDebt; // Total outstanding debt strategy has
        uint256 totalLoss; // Total loss that strategy has realized
        uint256 totalProfit; // Total gain that strategy has realized
        uint256 debtRatio; // % of asset allocation
        // Absolute cap on totalDebt, in asset units. type(uint256).max = uncapped, 0 = no allocation.
        // @dev Must stay the last field: StrategyConfig lives only as a mapping value, so appending is upgrade-safe.
        uint256 maxDebt;
    }

    /// @custom:storage-location erc7201:vault.storage.YieldVault
    struct VaultStorage {
        // VaultRewards contract address
        address _vaultRewards;
        // List of keeper addresses
        EnumerableSet.AddressSet _keepers;
        // List of maintainer addresses
        EnumerableSet.AddressSet _maintainers;
        //Fee on yield generated by strategies
        uint256 _performanceFee;
        // Minimum deposit limit. Default to 1
        /// @dev Do not set it to 0 as deposit() is checking if amount >= limit
        uint256 _minimumDepositLimit;
        // Decimal offset. 18 - collateral asset decimal.
        uint8 _offset;
        // Total debt ratio.
        uint256 _totalDebtRatio;
        // Total debt. Sum of debt of all strategies.
        uint256 _totalDebt;
        EnumerableSet.AddressSet _strategies;
        // Array of strategy in the order in which funds should be withdrawn.
        address[] _withdrawQueue;
        // Strategy address to its configuration
        mapping(address strategy => StrategyConfig) _strategyConfig;
    }

    // keccak256(abi.encode(uint256(keccak256("vault.storage.YieldVault")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VaultStorageLocation = 0xea9b954cc57c3e4e2cc61f2841492d7ea35a35ae7a8ac017d9e469b796800500;

    function _getVaultStorage() private pure returns (VaultStorage storage $) {
        assembly {
            $.slot := VaultStorageLocation
        }
    }

    /*/////////////////////////////////////////////////////////////
                    Constructor and initialize
    /////////////////////////////////////////////////////////////*/
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the vault.
    /// @dev Sets initial `owner_`. Computes decimal `_offset` (18 - asset decimals) if needed.
    /// @param name_ name for vault shares.
    /// @param symbol_ symbol for vault shares.
    /// @param asset_ Collateral asset address.
    /// @param owner_ Owner/governor address.
    function initialize(
        string memory name_,
        string memory symbol_,
        address asset_,
        address owner_
    ) public virtual initializer {
        _initializeYieldVault(name_, symbol_, asset_, owner_);
    }

    function _initializeYieldVault(
        string memory name_,
        string memory symbol_,
        address asset_,
        address owner_
    ) internal onlyInitializing {
        if (asset_ == address(0)) revert AddressIsNull();
        __ERC20_init(name_, symbol_);
        __ERC4626_init(IERC20(asset_));
        __ERC20Permit_init(name_);
        __Ownable_init(owner_);
        __Shutdownable_init();

        VaultStorage storage $ = _getVaultStorage();

        $._minimumDepositLimit = 1;

        uint8 _decimals = IERC20Metadata(asset_).decimals();
        if (_decimals > 18) {
            revert DecimalsIsGreaterThan18();
        }
        $._offset = 18 - _decimals;
    }

    modifier onlyKeeper() {
        _checkKeeper();
        _;
    }

    modifier onlyMaintainer() {
        _checkMaintainer();
        _;
    }

    /*/////////////////////////////////////////////////////////////
                            Getters
    /////////////////////////////////////////////////////////////*/

    /// @notice Returns the current credit line available to a strategy.
    /// @param strategy_ Strategy address.
    function creditLimit(address strategy_) external view returns (uint256) {
        VaultStorage storage $ = _getVaultStorage();
        return _availableCreditLimit($._strategyConfig[strategy_], $._totalDebtRatio, $._totalDebt);
    }

    function decimals() public view override(ERC20, ERC4626) returns (uint8) {
        return ERC4626.decimals();
    }

    function excessDebt(address strategy_) external view returns (uint256) {
        return _excessDebt(_getVaultStorage()._strategyConfig[strategy_]);
    }

    function getStrategies() external view returns (address[] memory) {
        return _getVaultStorage()._strategies.values();
    }

    function getStrategyConfig(address strategy_) external view returns (StrategyConfig memory) {
        return _getVaultStorage()._strategyConfig[strategy_];
    }

    function getWithdrawQueue() public view returns (address[] memory) {
        return _getVaultStorage()._withdrawQueue;
    }

    function isKeeper(address address_) public view returns (bool) {
        return _getVaultStorage()._keepers.contains(address_);
    }

    function isMaintainer(address address_) public view returns (bool) {
        return _getVaultStorage()._maintainers.contains(address_);
    }

    function keepers() external view returns (address[] memory) {
        return _getVaultStorage()._keepers.values();
    }

    function maintainers() external view returns (address[] memory) {
        return _getVaultStorage()._maintainers.values();
    }

    /// @inheritdoc ERC4626
    function maxDeposit(address receiver_) public view virtual override returns (uint256) {
        return _isDepositDisabled() ? 0 : super.maxDeposit(receiver_);
    }

    /// @inheritdoc ERC4626
    function maxMint(address receiver_) public view virtual override returns (uint256) {
        return _isDepositDisabled() ? 0 : super.maxMint(receiver_);
    }

    /// @inheritdoc ERC4626
    /// @dev Book value, not liquidity: a redeem reverts if idle plus what the withdraw queue returns falls short.
    function maxRedeem(address owner_) public view virtual override returns (uint256) {
        return isShutdown() ? 0 : super.maxRedeem(owner_);
    }

    /// @inheritdoc ERC4626
    /// @dev Book value, not liquidity: a withdraw reverts if idle plus what the withdraw queue returns falls short.
    function maxWithdraw(address owner_) public view virtual override returns (uint256) {
        return isShutdown() ? 0 : super.maxWithdraw(owner_);
    }

    function minimumDepositLimit() external view returns (uint256) {
        return _getVaultStorage()._minimumDepositLimit;
    }

    function vaultRewards() external view returns (address) {
        return _getVaultStorage()._vaultRewards;
    }

    /// @notice Returns the value of one vault share in underlying asset units.
    function pricePerShare() public view returns (uint256) {
        return convertToAssets(1e18);
    }

    function totalAssets() public view virtual override returns (uint256) {
        VaultStorage storage $ = _getVaultStorage();
        return $._totalDebt + super.totalAssets();
    }

    function totalDebt() external view returns (uint256) {
        return _getVaultStorage()._totalDebt;
    }

    function totalDebtOf(address strategy_) public view returns (uint256) {
        return _getVaultStorage()._strategyConfig[strategy_].totalDebt;
    }

    function totalDebtRatio() external view returns (uint256) {
        return _getVaultStorage()._totalDebtRatio;
    }

    function performanceFee() external view returns (uint256) {
        return _getVaultStorage()._performanceFee;
    }

    /// @notice Identifies the vault variant; the factory checks it when an implementation is set.
    function vaultType() external pure virtual returns (bytes32) {
        return keccak256("YieldVault");
    }

    function version() external pure returns (string memory) {
        return "1.3.0";
    }

    /// Below functions are added for compatibility with V6 strategies
    /// @notice This function is needed for compatibility with V6 strategies.
    /// @return owner address
    function governor() external view returns (address) {
        return owner();
    }

    /// @notice This function is needed for compatibility with V6 strategies.
    /// @return asset address
    function token() external view returns (address) {
        return asset();
    }

    /*/////////////////////////////////////////////////////////////
                            User functions
    /////////////////////////////////////////////////////////////*/

    /// @inheritdoc ERC4626
    function deposit(
        uint256 assets,
        address receiver
    ) public virtual override whenNotPaused whenNotShutdown returns (uint256) {
        if (assets < _getVaultStorage()._minimumDepositLimit) revert AmountIsBelowDepositLimit();
        return super.deposit(assets, receiver);
    }

    /// @inheritdoc ERC4626
    function mint(
        uint256 shares,
        address receiver
    ) public virtual override whenNotPaused whenNotShutdown returns (uint256) {
        uint256 _assets = previewMint(shares);
        if (_assets < _getVaultStorage()._minimumDepositLimit) revert AmountIsBelowDepositLimit();
        return super.mint(shares, receiver);
    }

    /// @inheritdoc ERC4626
    function withdraw(uint256 assets_, address receiver_, address owner_) public virtual override returns (uint256) {
        _beforeWithdraw(assets_);
        return super.withdraw(assets_, receiver_, owner_);
    }

    /// @inheritdoc ERC4626
    function redeem(uint256 shares_, address receiver_, address owner_) public virtual override returns (uint256) {
        if (shares_ == 0) revert ZeroShares();
        _beforeWithdraw(previewRedeem(shares_));
        return super.redeem(shares_, receiver_, owner_);
    }

    /*/////////////////////////////////////////////////////////////
                            Strategy functions
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice onlyStrategy:: Strategy call this in regular interval to report profit, loss or payback.
     * @dev Only callable by active strategies. profit_ and loss_ can not be > 0 at the same time.
     * @dev The balance check is net: the strategy must hold `profit_ + payback_ - creditLine`, not the gross amount,
     * since the credit line is settled against it. Gross-accounting strategies (required for classic pools) still pass
     * and just hold more than needed. Reported profit is trusted up to the credit line.
     * @param profit_ yield generated by strategy. Strategy get performance fee on this amount
     * @param loss_  Decreases debt and debtRatio. Increases loss in record.
     * @param payback_ strategy willing to payback outstanding above debtLimit. no performance fee on this amount.
     */
    function reportEarning(uint256 profit_, uint256 loss_, uint256 payback_) external {
        VaultStorage storage $ = _getVaultStorage();
        address _strategy = msg.sender;

        StrategyConfig storage _config = $._strategyConfig[_strategy];

        if (!_config.active) revert StrategyIsNotActive();
        if (profit_ > 0 && loss_ > 0) revert ProfitAndLossCannotBeReportedTogether();

        // handle performance fee
        if (profit_ > 0) {
            _config.totalProfit += profit_;
            uint256 _performanceFee = $._performanceFee;
            if (_performanceFee > 0) {
                uint256 _fee = (profit_ * _performanceFee) / MAX_BPS;
                // Mint shares equal to fee
                if (_fee > 0) {
                    uint256 _assetsLeftToHolders = totalAssets() + profit_ - _fee;
                    uint256 _feeShares = _fee.mulDiv(totalSupply() + 10 ** _decimalsOffset(), _assetsLeftToHolders + 1); // Same as `_convertToShares` (floor)
                    _mint(IStrategy(_strategy).feeCollector(), _feeShares);
                    emit PerformanceFeePaid(_strategy, _config.totalDebt, profit_, _fee);
                }
            }
        }

        if (loss_ > 0) {
            _reportLoss($, _strategy, loss_);
        }
        uint256 _expectedPayback = _excessDebt(_config);
        // Make sure strategy do not report profit until excessDebt is paid.
        if (profit_ > 0 && payback_ < _expectedPayback) revert IncorrectPayback(payback_, _expectedPayback);
        uint256 _actualPayback = Math.min(_expectedPayback, payback_);
        if (_actualPayback > 0) {
            _config.totalDebt -= _actualPayback;
            $._totalDebt -= _actualPayback;
        }

        uint256 _creditLine = _availableCreditLimit(_config, $._totalDebtRatio, $._totalDebt);
        if (_creditLine > 0) {
            _config.totalDebt += _creditLine;
            $._totalDebt += _creditLine;
        }

        // Credit line nets against reported profit + payback, so the strategy only needs to hold the difference.
        uint256 _grossRequired = profit_ + payback_;
        uint256 _netRequired = _grossRequired > _creditLine ? _grossRequired - _creditLine : 0;
        if (IERC20(asset()).balanceOf(_strategy) < _netRequired) revert InsufficientBalance();

        uint256 _totalPayback = profit_ + _actualPayback;
        // After payback, if strategy has credit line available then send more fund to strategy
        // If payback is more than available credit line then get fund from strategy
        if (_totalPayback < _creditLine) {
            IERC20(asset()).safeTransfer(_strategy, _creditLine - _totalPayback);
        } else if (_totalPayback > _creditLine) {
            IERC20(asset()).safeTransferFrom(_strategy, address(this), _totalPayback - _creditLine);
        }

        emit EarningReported(_strategy, profit_, loss_, _actualPayback, _config.totalDebt, $._totalDebt, _creditLine);
    }

    /**
     * @notice onlyStrategy:: Report loss outside of rebalance activity.
     * @dev Some strategies pay deposit fee thus realizing loss at deposit.
     * For example: Curve's 3vault has some slippage due to deposit of one asset in 3vault.
     * Strategy may want report this loss instead of waiting for next rebalance.
     * @param loss_ Loss that strategy want to report
     */
    function reportLoss(uint256 loss_) external {
        if (loss_ > 0) {
            VaultStorage storage $ = _getVaultStorage();
            if (!$._strategyConfig[msg.sender].active) revert StrategyIsNotActive();
            _reportLoss($, msg.sender, loss_);
            emit LossReported(msg.sender, loss_);
        }
    }

    /// @notice onlyStrategy:: Repay debt by transferring assets back to the vault.
    /// @param amount_ Amount of assets to repay.
    function repayDebt(uint256 amount_) external {
        if (!_getVaultStorage()._strategyConfig[msg.sender].active) revert StrategyIsNotActive();
        _reduceStrategyDebt(msg.sender, amount_);
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), amount_);
        emit StrategyDebtRepaid(msg.sender, amount_);
    }

    /*/////////////////////////////////////////////////////////////
                            Owner functions
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice onlyOwner:: Add strategy. Once strategy is added it can call rebalance and
     * borrow fund from vault and invest that fund in provider/lender.
     * @param strategy_ Strategy address
     * @param debtRatio_ Vault fund allocation to this strategy
     */
    function addStrategy(address strategy_, uint256 debtRatio_) public onlyOwner {
        if (strategy_ == address(0)) revert AddressIsNull();

        VaultStorage storage $ = _getVaultStorage();
        if ($._strategyConfig[strategy_].active) revert StrategyIsActive();
        $._totalDebtRatio = $._totalDebtRatio + debtRatio_;
        if ($._totalDebtRatio > MAX_BPS) revert InvalidDebtRatio();

        StrategyConfig memory newStrategy = StrategyConfig({
            active: true,
            totalDebt: 0,
            totalLoss: 0,
            totalProfit: 0,
            debtRatio: debtRatio_,
            maxDebt: type(uint256).max
        });
        $._strategyConfig[strategy_] = newStrategy;
        $._strategies.add(strategy_);
        $._withdrawQueue.push(strategy_);
        emit StrategyAdded(strategy_, debtRatio_, $._totalDebtRatio);
    }

    /**
     * @notice onlyOwner:: Remove strategy.
     * @dev If strategy has non-zero debt then it can NOT be removed.
     * @dev Removal of strategy will lead to update in withdraw queue as well. Make sure
     * order of withdraw queue remains same.
     * @param strategy_ address of strategy to remove.
     */
    function removeStrategy(address strategy_) external onlyOwner {
        VaultStorage storage $ = _getVaultStorage();
        StrategyConfig memory _strategyToRemove = $._strategyConfig[strategy_];
        if (!_strategyToRemove.active) revert StrategyIsNotActive();
        if (_strategyToRemove.totalDebt != 0) revert TotalDebtShouldBeZero();
        // Adjust totalDebtRatio
        $._totalDebtRatio -= _strategyToRemove.debtRatio;
        // Remove strategy
        delete $._strategyConfig[strategy_];
        $._strategies.remove(strategy_);
        // use new length of _strategies to create new withdraw queue
        address[] memory _withdrawQueue = new address[]($._strategies.length());
        // After removal of strategy, withdrawQueue.length > strategies.length
        address[] memory _currentWithdrawQueue = $._withdrawQueue;
        uint256 _len = _currentWithdrawQueue.length;
        uint256 j;
        for (uint256 i; i < _len; i++) {
            if (_currentWithdrawQueue[i] != strategy_) {
                _withdrawQueue[j] = _currentWithdrawQueue[i];
                j++;
            }
        }
        $._withdrawQueue = _withdrawQueue;
        emit StrategyRemoved(strategy_, _strategyToRemove.debtRatio, $._totalDebtRatio);
    }

    /**
     * @notice onlyOwner:: Transfer given ERC20 token to given address
     * @param fromToken_ Token address to sweep
     * @param to_ address where tokens will be sent
     */
    function sweep(address fromToken_, address to_) external onlyOwner {
        if (to_ == address(0)) revert AddressIsNull();
        if (fromToken_ == asset()) revert FromTokenCannotBeAsset();
        uint256 _amount = IERC20(fromToken_).balanceOf(address(this));
        if (_amount == 0) return;
        IERC20(fromToken_).safeTransfer(to_, _amount);
        emit Swept(fromToken_, to_, _amount);
    }

    /**
     * @notice OnlyOwner:: Update minimum deposit limit
     * @param newLimit_ New minimum deposit limit
     */
    function updateMinimumDepositLimit(uint256 newLimit_) external onlyOwner {
        if (newLimit_ == 0) revert MinimumDepositLimitCannotBeZero();

        VaultStorage storage $ = _getVaultStorage();
        emit UpdatedMinimumDepositLimit($._minimumDepositLimit, newLimit_);
        $._minimumDepositLimit = newLimit_;
    }

    /**
     * @notice OnlyOwner:: Update vault rewards address for this vault
     * @param newVaultRewards_ new vault rewards address
     */
    function updateVaultRewards(address newVaultRewards_) external onlyOwner {
        if (newVaultRewards_ == address(0)) revert AddressIsNull();

        VaultStorage storage $ = _getVaultStorage();
        emit UpdatedVaultRewards($._vaultRewards, newVaultRewards_);
        $._vaultRewards = newVaultRewards_;
    }

    /**
     * @notice OnlyOwner:: Update performance fee for this vault
     * @dev Format: 1500 = 15% fee, 100 = 1%. Capped at MAX_PERFORMANCE_FEE (20%).
     * @param newPerformanceFee_ new performance fee
     */
    function updatePerformanceFee(uint256 newPerformanceFee_) external onlyOwner {
        if (newPerformanceFee_ > MAX_PERFORMANCE_FEE) revert InputIsHigherThanMaxLimit();

        VaultStorage storage $ = _getVaultStorage();
        emit UpdatedPerformanceFee($._performanceFee, newPerformanceFee_);
        $._performanceFee = newPerformanceFee_;
    }

    /*/////////////////////////////////////////////////////////////
                            Keeper functions
    /////////////////////////////////////////////////////////////*/

    /// @notice onlyKeeper:: Pause vault operations.
    /// When paused: deposit and mint are disabled; withdraw and redeem still work.
    function pause() external onlyKeeper {
        _pause();
    }

    /// @notice onlyKeeper:: Resume vault operations previously paused.
    function unpause() external onlyKeeper {
        _unpause();
    }

    /// @notice onlyKeeper:: Shut the vault down (keeper-only).
    /// When shutdown: deposit, mint, withdraw and redeem are disabled.
    function shutdown() external onlyKeeper {
        _shutdown();
    }

    /// @notice onlyKeeper:: Restart the vault from a shutdown state.
    function restart() external onlyKeeper {
        _restart();
    }

    /**
     * @notice Add given address in keepers list.
     * @param keeperAddress_ keeper address to add.
     */
    function addKeeper(address keeperAddress_) external onlyKeeper {
        if (!_getVaultStorage()._keepers.add(keeperAddress_)) revert AddInListFailed();
        emit KeeperAdded(keeperAddress_);
    }

    /**
     * @notice Remove given address from keepers list.
     * @param keeperAddress_ keeper address to remove.
     */
    function removeKeeper(address keeperAddress_) external onlyKeeper {
        if (!_getVaultStorage()._keepers.remove(keeperAddress_)) revert RemoveFromListFailed();
        emit KeeperRemoved(keeperAddress_);
    }

    /**
     * @notice Add given address in maintainers list.
     * @param maintainerAddress_ maintainer address to add.
     */
    function addMaintainer(address maintainerAddress_) external onlyKeeper {
        if (!_getVaultStorage()._maintainers.add(maintainerAddress_)) revert AddInListFailed();
        emit MaintainerAdded(maintainerAddress_);
    }

    /**
     * @notice Remove given address from maintainers list.
     * @param maintainerAddress_ maintainer address to remove.
     */
    function removeMaintainer(address maintainerAddress_) external onlyKeeper {
        if (!_getVaultStorage()._maintainers.remove(maintainerAddress_)) revert RemoveFromListFailed();
        emit MaintainerRemoved(maintainerAddress_);
    }

    /*/////////////////////////////////////////////////////////////
                            Maintainer functions
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice onlyMaintainer:: Update debt ratio.
     * @dev A strategy is retired when debtRatio is 0
     * @dev As debtRatio impacts vault level external deposit fee hence recalculate it after updating debtRatio.
     * @param strategy_ Strategy address for which debt ratio is being updated
     * @param debtRatio_ New debt ratio
     */
    function updateDebtRatio(address strategy_, uint256 debtRatio_) external onlyMaintainer {
        VaultStorage storage $ = _getVaultStorage();
        StrategyConfig storage _config = $._strategyConfig[strategy_];
        if (!_config.active) revert StrategyIsNotActive();
        // Update totalDebtRatio
        $._totalDebtRatio = ($._totalDebtRatio - _config.debtRatio) + debtRatio_;
        if ($._totalDebtRatio > MAX_BPS) revert InvalidDebtRatio();
        emit UpdatedStrategyDebtRatio(strategy_, _config.debtRatio, debtRatio_, $._totalDebtRatio);
        // Write to storage
        _config.debtRatio = debtRatio_;
    }

    /**
     * @notice Update absolute cap on a strategy's debt, in asset units.
     * @dev type(uint256).max = uncapped, 0 = no allocation. Raising is onlyOwner; lowering is also allowed
     * for keepers and maintainers so risk can be cut quickly (e.g. 0 in an emergency).
     * Upgrading a 1.0.0 vault: existing strategies read 0 after the upgrade, so the owner must set each one
     * to type(uint256).max in the same transaction as the upgrade (e.g. one Safe MultiSend batch).
     * Debt above a lowered cap becomes excessDebt and is repaid on the strategy's next rebalance.
     * @param strategy_ Strategy address for which max debt is being updated
     * @param maxDebt_ New max debt
     */
    function updateMaxDebt(address strategy_, uint256 maxDebt_) external {
        StrategyConfig storage _config = _getVaultStorage()._strategyConfig[strategy_];
        if (!_config.active) revert StrategyIsNotActive();
        uint256 _oldMaxDebt = _config.maxDebt;
        if (maxDebt_ > _oldMaxDebt) {
            _checkOwner();
        } else if (msg.sender != owner() && !isKeeper(msg.sender) && !isMaintainer(msg.sender)) {
            revert CallerIsNotKeeper();
        }
        emit UpdatedStrategyMaxDebt(strategy_, _oldMaxDebt, maxDebt_);
        _config.maxDebt = maxDebt_;
    }

    /**
     * @notice onlyMaintainer:: Update withdraw queue.
     * @dev The vault typically maintains a buffer to satisfy withdrawal requests.
     * Any request exceeding the buffer level will be processed through the withdrawQueue.
     * In this case, withdrawQueue[0] will be the first strategy to receive the withdrawal request.
     * @param withdrawQueue_ List of strategy ordered by withdrawal priority.
     */
    function updateWithdrawQueue(address[] memory withdrawQueue_) external onlyMaintainer {
        VaultStorage storage $ = _getVaultStorage();
        uint256 _length = withdrawQueue_.length;
        if (_length != $._withdrawQueue.length || _length != $._strategies.length()) revert ArrayLengthMismatch();

        // Check for duplicates and validate strategies
        for (uint256 i; i < _length; i++) {
            address strategy = withdrawQueue_[i];
            if (!$._strategyConfig[strategy].active) revert StrategyIsNotActive();

            // Check for duplicates by comparing with previous elements
            for (uint256 j; j < i; j++) {
                if (withdrawQueue_[j] == strategy) revert DuplicateStrategyInQueue();
            }
        }

        $._withdrawQueue = withdrawQueue_;
        emit UpdatedWithdrawQueue();
    }

    /*/////////////////////////////////////////////////////////////
                            Internal functions
    /////////////////////////////////////////////////////////////*/

    function _beforeWithdraw(uint256 assets_) internal whenNotShutdown {
        if (assets_ == 0) revert ZeroAssets();
        uint256 _assetsHere = _assetsInVault();
        // If we do not have enough assets in vault then withdraw from strategy.
        if (assets_ > _assetsHere) {
            // Strategy may withdraw less than requested
            _assetsHere = _assetsHere + _withdrawFromStrategy(assets_ - _assetsHere);
            if (assets_ > _assetsHere) revert AssetsCanNotBeWithdrawn(_assetsHere);
        }
    }

    /**
     * @dev Handle a strategy-reported loss.
     *
     * Decreases the strategy's accounting to reflect an actual loss realized by the
     * strategy. The function updates the strategy's totalLoss and reduces both the
     * strategy and vault-level totalDebt. It also reduces the strategy's debtRatio
     * (and the vault's aggregated `_totalDebtRatio`) proportionally so the
     * strategy's credit limit is reduced and funds can be returned to the vault
     * more quickly. If `maxDebt` was the binding limit before the loss, it is
     * also reduced by the part of the loss below the cap, so the credit line does
     * not refill the loss. A loss of at least `SEVERE_LOSS_BPS` of totalAssets
     * pauses deposits until a keeper unpauses.
     *
     * @param $ Vault storage pointer used to update global and per-strategy state.
     * @param strategy_ Address of the strategy reporting the loss.
     * @param loss_ Amount of asset value lost and to be accounted for.
     */
    function _reportLoss(VaultStorage storage $, address strategy_, uint256 loss_) internal {
        StrategyConfig storage _config = $._strategyConfig[strategy_];
        if (_config.totalDebt < loss_) revert LossTooHigh();
        uint256 _totalAssetsBefore = totalAssets();
        if (loss_ * MAX_BPS >= _totalAssetsBefore * SEVERE_LOSS_BPS && !paused()) _pause();
        uint256 _maxDebt = _config.maxDebt;
        bool _capWasBinding = _maxDebt < (_config.debtRatio * _totalAssetsBefore) / MAX_BPS;

        // increase loss of strategy
        _config.totalLoss += loss_;
        // decrease debt for strategy and vault aka global
        _config.totalDebt -= loss_;
        $._totalDebt -= loss_;

        // cut the cap by the part of the loss below it; debt still above the cap is left to excessDebt
        if (_capWasBinding && _maxDebt > _config.totalDebt) {
            uint256 _newMaxDebt = _maxDebt - Math.min(loss_, _maxDebt - _config.totalDebt);
            emit UpdatedStrategyMaxDebt(strategy_, _maxDebt, _newMaxDebt);
            _config.maxDebt = _newMaxDebt;
        }

        // calculate change in debtRatio; a loss that wipes out all assets drops the full ratio
        uint256 _totalAssets = totalAssets();
        uint256 _deltaDebtRatio = _totalAssets > 0
            ? Math.min((loss_ * MAX_BPS) / _totalAssets, _config.debtRatio)
            : _config.debtRatio;
        // decrease debtRatio for strategy and vault aka global
        _config.debtRatio -= _deltaDebtRatio;
        $._totalDebtRatio -= _deltaDebtRatio;
    }

    /**
     * @dev Withdraw up to `assets_` from strategies following the configured
     * withdraw queue order.
     *
     * Iterates over the vault's withdraw queue and calls `withdraw` on each
     * strategy until the requested amount is satisfied or the queue is exhausted.
     * Uses `try/catch` to skip strategies that revert. For each successful
     * withdrawal the strategy's recorded `totalDebt` and the vault's global
     * `_totalDebt` are decreased by the recovered amount (bounded by current
     * strategy debt). The function may return less than `assets_` if strategies
     * cannot provide the full amount.
     *
     * @param assets_ The desired amount of assets to withdraw from strategies.
     * @return The actual amount of assets withdrawn and transferred to the vault.
     */
    function _withdrawFromStrategy(uint256 assets_) internal returns (uint256) {
        VaultStorage storage $ = _getVaultStorage();
        // Withdraw assets from queue
        IERC20 _asset = IERC20(asset());
        uint256 _totalAssetsWithdrawn;
        address[] memory _withdrawQueue = $._withdrawQueue;
        uint256 _len = _withdrawQueue.length;
        for (uint256 i; i < _len; i++) {
            uint256 _assetsNeeded = assets_ - _totalAssetsWithdrawn;
            address _currentStrategy = _withdrawQueue[i];
            uint256 _debt = $._strategyConfig[_currentStrategy].totalDebt;
            if (_debt == 0) continue;

            // Should not withdraw more than current debt of strategy.
            _assetsNeeded = Math.min(_assetsNeeded, _debt);
            uint256 _balanceBefore = _asset.balanceOf(address(this));
            try IStrategy(_currentStrategy).withdraw(_assetsNeeded) {
                uint256 _assetsWithdrawn = _asset.balanceOf(address(this)) - _balanceBefore;

                // Reduce debt by min(currentDebt, amount received)
                uint256 _debtToReduce = Math.min(_debt, _assetsWithdrawn);
                // update strategy debt and global debt
                $._strategyConfig[_currentStrategy].totalDebt -= _debtToReduce;
                $._totalDebt -= _debtToReduce;

                _totalAssetsWithdrawn += _assetsWithdrawn;
            } catch {
                continue;
            }
            if (_totalAssetsWithdrawn >= assets_) {
                // withdraw done
                break;
            }
        }
        return _totalAssetsWithdrawn;
    }

    /**
     * @dev Reduce a strategy's debt accounting by up to `amount_`.
     * Uses `min(totalDebt, amount_)` to avoid underflow and future proof.
     */
    function _reduceStrategyDebt(address strategy_, uint256 amount_) internal {
        VaultStorage storage $ = _getVaultStorage();
        StrategyConfig storage _config = $._strategyConfig[strategy_];

        if (amount_ > _config.totalDebt) revert RepayAmountExceedsDebt(amount_, _config.totalDebt);
        if (amount_ > 0) {
            _config.totalDebt -= amount_;
            $._totalDebt -= amount_;
        }
    }

    /**
     * @dev Overridden ERC4626 _deposit() to revert when 0 shares would be minted, so assets can't be absorbed.
     */
    function _deposit(address caller_, address receiver_, uint256 assets_, uint256 shares_) internal virtual override {
        if (shares_ == 0) revert ZeroShares();
        super._deposit(caller_, receiver_, assets_, shares_);
    }

    /**
     * @dev Overridden ERC20 _update() to updateReward() before mint, burn and transfer.
     */
    function _update(address from, address to, uint256 value) internal override(ERC20) {
        address _vaultRewards = _getVaultStorage()._vaultRewards;
        if (_vaultRewards != address(0)) {
            if (from != address(0)) {
                IVaultRewards(_vaultRewards).updateReward(from);
            }
            if (to != address(0)) {
                IVaultRewards(_vaultRewards).updateReward(to);
            }
        }
        ERC20._update(from, to, value);
    }

    /*/////////////////////////////////////////////////////////////
                        Internal view functions
    /////////////////////////////////////////////////////////////*/

    function _assetsInVault() internal view virtual returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    /**
     * @dev Compute how much additional credit a strategy can receive.
     *
     * The available credit is the minimum of
     * - the strategy-level remaining credit determined by its `debtRatio` and total vault value,
     * - the remaining vault-level credit determined by `totalDebtRatio_`,
     * - the assets currently held in the vault.
     * Returns zero if the vault is shutdown or if either strategy or vault credit limit is reached.
     *
     * @param config_ Strategy configuration.
     * @param totalDebtRatio_ Current aggregated debt ratio of the vault.
     * @param totalDebt_ Current aggregated total debt of the vault.
     * @return The amount of assets that can be allocated to the strategy.
     */
    function _availableCreditLimit(
        StrategyConfig memory config_,
        uint256 totalDebtRatio_,
        uint256 totalDebt_
    ) internal view returns (uint256) {
        if (isShutdown()) {
            return 0;
        }
        uint256 _totalValue = totalAssets();
        uint256 _strategyLimit = _strategyDebtLimit(config_, _totalValue);
        uint256 _currentDebt = config_.totalDebt;
        if (_currentDebt >= _strategyLimit) {
            return 0;
        }

        uint256 _vaultDebtLimit = (totalDebtRatio_ * _totalValue) / MAX_BPS;
        if (totalDebt_ >= _vaultDebtLimit) {
            return 0;
        }
        // take min of available debt at strategy level and at vault level.
        uint256 _available = Math.min((_strategyLimit - _currentDebt), (_vaultDebtLimit - totalDebt_));
        // take min of asset balance here and available
        return Math.min(_assetsInVault(), _available);
    }

    function _checkKeeper() internal view {
        if (msg.sender != owner() && !isKeeper(msg.sender)) revert CallerIsNotKeeper();
    }

    function _checkMaintainer() internal view {
        if (msg.sender != owner() && !isMaintainer(msg.sender)) revert CallerIsNotMaintainer();
    }

    function _decimalsOffset() internal view override returns (uint8) {
        return _getVaultStorage()._offset;
    }

    /**
     * @dev Calculate a strategy's excess debt relative to its debt ratio limit.
     *
     * If a strategy's `totalDebt` exceeds the maximum allowed debt, the function
     * returns the difference (i.e., the excess that should be repaid). If the
     * vault is shutdown the entire current debt is considered excess.
     *
     * @param config_ Strategy configuration.
     * @return The excess debt amount (zero when within limits).
     */
    function _excessDebt(StrategyConfig memory config_) internal view returns (uint256) {
        uint256 _currentDebt = config_.totalDebt;
        if (isShutdown()) {
            return _currentDebt;
        }
        uint256 _maxDebt = _strategyDebtLimit(config_, totalAssets());
        return _currentDebt > _maxDebt ? (_currentDebt - _maxDebt) : 0;
    }

    function _isDepositDisabled() internal view returns (bool) {
        return paused() || isShutdown();
    }

    /// @dev Strategy debt limit: min(debtRatio share of totalValue_, maxDebt).
    function _strategyDebtLimit(StrategyConfig memory config_, uint256 totalValue_) internal pure returns (uint256) {
        return Math.min((config_.debtRatio * totalValue_) / MAX_BPS, config_.maxDebt);
    }

    /*/////////////////////////////////////////////////////////////
                        upgrade control functions
    /////////////////////////////////////////////////////////////*/

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
