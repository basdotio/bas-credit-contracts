// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";

/// @notice Minimal ERC-8004 identity registry for tests: sequential ids from 1, transferable, burnable.
contract MockIdentityRegistry is ERC721 {
    uint256 public next = 1;

    constructor() ERC721("AgentIdentity", "AGENT") {}

    function register(address to) external returns (uint256 id) {
        id = next++;
        _mint(to, id);
    }

    function burn(uint256 id) external {
        require(ownerOf(id) == msg.sender, "not owner");
        _burn(id);
    }
}
