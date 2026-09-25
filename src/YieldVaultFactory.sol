// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IYieldVault} from "./interfaces/IYieldVault.sol";

/**
 * @title YieldVaultFactory
 * @notice Factory contract for creating YieldVault instances with owner controls
 * @dev Owner can update the implementation address for proxy deployments
 */
contract YieldVaultFactory is Ownable2Step {
    bytes32 public constant YIELD_VAULT = keccak256("YieldVault");
    bytes32 public constant WHITELISTED_YIELD_VAULT = keccak256("WhitelistedYieldVault");

    /// @notice Address of the YieldVault implementation contract (for proxy deployments)
    address public vaultImplementation;

    /// @notice Address of the Whitelisted YieldVault implementation contract (for proxy deployments)
    address public whitelistedVaultImplementation;

    /// @notice Emitted when a new upgradable vault is created
    /// @param vault Address of the newly created vault proxy
    /// @param name Name of the vault token
    /// @param symbol Symbol of the vault token
    /// @param asset Address of the underlying asset
    /// @param owner Owner of the vault
    event VaultCreated(address indexed vault, string name, string symbol, address indexed asset, address indexed owner);

    /// @notice Emitted when a new upgradable Whitelisted YieldVault is created
    /// @param vault Address of the newly created whitelisted vault proxy
    /// @param name Name of the vault token
    /// @param symbol Symbol of the vault token
    /// @param asset Address of the underlying asset
    /// @param owner Owner of the vault
    event WhitelistedVaultCreated(
        address indexed vault,
        string name,
        string symbol,
        address indexed asset,
        address indexed owner
    );

    /// @notice Emitted when the implementation address is updated
    /// @param oldImplementation Previous implementation address
    /// @param newImplementation New implementation address
    event ImplementationUpdated(address indexed oldImplementation, address indexed newImplementation);

    /// @notice Emitted when the whitelisted implementation address is updated
    /// @param oldImplementation Previous whitelisted implementation address
    /// @param newImplementation New whitelisted implementation address
    event WhitelistedImplementationUpdated(address indexed oldImplementation, address indexed newImplementation);

    error AddressIsNull();
    error ImplementationIsNotContract();
    error ImplementationTypeMismatch();

    /**
     * @notice Constructor sets implementations and initial owner
     * @param vaultImplementation_ Address of the YieldVault implementation contract (for proxy deployments)
     * @param whitelistedVaultImplementation_ Address of the Whitelisted YieldVault implementation (optional: can be zero)
     * @param owner_ Address of the initial owner
     */
    constructor(address vaultImplementation_, address whitelistedVaultImplementation_, address owner_) Ownable(owner_) {
        _validateImplementation(vaultImplementation_, YIELD_VAULT);
        vaultImplementation = vaultImplementation_;

        if (whitelistedVaultImplementation_ != address(0)) {
            _validateImplementation(whitelistedVaultImplementation_, WHITELISTED_YIELD_VAULT);
            whitelistedVaultImplementation = whitelistedVaultImplementation_;
        }
    }

    function version() external pure returns (string memory) {
        return "1.3.0";
    }

    /**
     * @notice Updates the YieldVault implementation address
     * @dev Only callable by the owner
     * @param newImplementation_ Address of the new YieldVault implementation contract
     */
    function updateImplementation(address newImplementation_) external onlyOwner {
        _validateImplementation(newImplementation_, YIELD_VAULT);
        address oldImplementation = vaultImplementation;
        vaultImplementation = newImplementation_;
        emit ImplementationUpdated(oldImplementation, newImplementation_);
    }

    /**
     * @notice Updates the Whitelisted YieldVault implementation address
     * @dev Only callable by the owner
     * @param newImplementation_ Address of the new WhitelistedYieldVault implementation contract
     */
    function updateWhitelistedImplementation(address newImplementation_) external onlyOwner {
        _validateImplementation(newImplementation_, WHITELISTED_YIELD_VAULT);
        address oldImplementation = whitelistedVaultImplementation;
        whitelistedVaultImplementation = newImplementation_;
        emit WhitelistedImplementationUpdated(oldImplementation, newImplementation_);
    }

    /**
     * @notice Creates a new upgradable YieldVault
     * @param name_ Name of the vault token (e.g., "Vesper vault USDC")
     * @param symbol_ Symbol of the vault token (e.g., "vUSDC")
     * @param asset_ Address of the underlying asset (ERC20 token)
     * @param owner_ Address that will own the created vault
     * @return _vault Address of the newly created vault
     */
    function createVault(
        string memory name_,
        string memory symbol_,
        address asset_,
        address owner_
    ) public onlyOwner returns (address _vault) {
        _vault = _deployVault(vaultImplementation, name_, symbol_, asset_, owner_);
        emit VaultCreated(_vault, name_, symbol_, asset_, owner_);

        return _vault;
    }

    /**
     * @notice Creates a new upgradable Whitelisted YieldVault
     * @param name_ Name of the vault token (e.g., "Vesper vault USDC")
     * @param symbol_ Symbol of the vault token (e.g., "vUSDC")
     * @param asset_ Address of the underlying asset (ERC20 token)
     * @param owner_ Address that will own the created vault
     * @return _vault Address of the newly created vault
     */
    function createWhitelistedVault(
        string memory name_,
        string memory symbol_,
        address asset_,
        address owner_
    ) public onlyOwner returns (address _vault) {
        if (whitelistedVaultImplementation == address(0)) revert AddressIsNull();
        _vault = _deployVault(whitelistedVaultImplementation, name_, symbol_, asset_, owner_);
        emit WhitelistedVaultCreated(_vault, name_, symbol_, asset_, owner_);

        return _vault;
    }

    function _deployVault(
        address implementation,
        string memory name_,
        string memory symbol_,
        address asset_,
        address owner_
    ) internal returns (address _vault) {
        if (asset_ == address(0)) revert AddressIsNull();

        bytes memory initData = abi.encodeWithSignature(
            "initialize(string,string,address,address)",
            name_,
            symbol_,
            asset_,
            owner_
        );
        ERC1967Proxy proxy = new ERC1967Proxy(implementation, initData);
        _vault = address(proxy);
    }

    /// @dev Reverts unless `implementation_` is a contract reporting `expectedType_` from `vaultType()`.
    function _validateImplementation(address implementation_, bytes32 expectedType_) internal view {
        if (implementation_ == address(0)) revert AddressIsNull();
        if (implementation_.code.length == 0) revert ImplementationIsNotContract();
        try IYieldVault(implementation_).vaultType() returns (bytes32 _vaultType) {
            if (_vaultType != expectedType_) revert ImplementationTypeMismatch();
        } catch {
            revert ImplementationTypeMismatch();
        }
    }
}
