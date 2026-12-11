// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";

/// @notice Minimal ERC-8004 identity registry for tests: sequential ids from 1, transferable, burnable.
///         `register()` and `register(uri)` mint to the caller (as upstream's mock); `register(to)` mints to `to`.
///         `registerZero(to)` mints identity 0, which exists on the mainnet registry but which the sequence never
///         reaches (V-14).
contract MockIdentityRegistry is ERC721 {
    uint256 public next = 1;
    mapping(uint256 => string) public agentURI;

    constructor() ERC721("AgentIdentity", "AGENT") {}

    function register(address to) external returns (uint256 id) {
        id = next++;
        _mint(to, id);
    }

    function register(string calldata uri) external returns (uint256 id) {
        id = next++;
        _mint(msg.sender, id);
        agentURI[id] = uri;
    }

    function register() external returns (uint256 id) {
        id = next++;
        _mint(msg.sender, id);
    }

    function registerZero(address to) external returns (uint256 id) {
        _mint(to, 0); // id stays 0
    }

    function burn(uint256 id) external {
        require(ownerOf(id) == msg.sender, "not owner");
        _burn(id);
    }
}
