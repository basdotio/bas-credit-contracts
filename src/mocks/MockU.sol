// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice 18-decimal stand-in for $U on testnets and in tests. Anyone can mint.
contract MockU is ERC20 {
    constructor() ERC20("Mock United Stables", "U") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
