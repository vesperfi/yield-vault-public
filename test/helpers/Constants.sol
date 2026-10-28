// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

library Constants {
    bytes32 internal constant INITIALIZABLE_STORAGE =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    uint256 internal constant MAX_BPS = 10_000;

    uint256 internal constant ONE_YEAR = 365.25 days;
}
