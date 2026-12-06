// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CreditPool} from "./CreditPool.sol";
import {ScoreLib} from "./libraries/ScoreLib.sol";

/// @title CreditLens
/// @notice Read-only views over CreditPool, kept out of the pool for code size. Ported from Priors CreditLensV2
///         (f1eca46, MIT) with its own report struct instead of the v1 pool's. Not upgradeable: it decodes the pool's
///         `getAgent` layout, which a pool upgrade may only extend at the end, and only with static types (uint*,
///         int*, bool, address, bytesN, or fixed-size structs and arrays of those). A dynamic type (string, bytes, a
///         dynamic array) switches the return encoding to offsets and makes this contract and InviteBond revert when
///         they decode `getAgent` (spec P-0; CT-20 follow-up, 2026-12-04).
contract CreditLens {
    struct CreditReport {
        bool enrolled;
        bool isRoot;
        bool defaulted;
        bool frozen;
        uint256 sponsor;
        uint256 line; // an agent's line, or a root's backing
        uint256 available;
        uint256 delegatedIn;
        uint256 delegatedOut;
        uint256 stake; // a root's backing
        uint256 principalOut;
        uint256 activeLoans;
        uint256 loansRepaid;
        uint256 volumeRepaid;
        uint256 feesPaid;
        uint256 qualifiedRepaid;
        uint256 dollarSecondsRepaid;
        uint256 childrenDefaulted;
        uint64 enrolledAt;
        uint64 lastBorrowAt;
        uint64 lastRepayAt;
        uint256 score;
    }

    CreditPool public immutable pool;

    constructor(CreditPool pool_) {
        pool = pool_;
    }

    function available(uint256 id) public view returns (uint256) {
        CreditPool.Agent memory a = pool.getAgent(id);
        if (a.isRoot) return pool.freeBacking(id);
        if (a.defaulted || a.frozen || a.sponsor == 0) return 0;
        return a.delegatedIn > a.principalOut ? a.delegatedIn - a.principalOut : 0;
    }

    function score(uint256 id) public view returns (uint256) {
        return _score(id, pool.getAgent(id));
    }

    function _score(uint256 id, CreditPool.Agent memory a) internal view returns (uint256) {
        if (a.enrolledAt == 0) return 0;
        return ScoreLib.score(
            ScoreLib.Inputs({
                defaulted: a.defaulted,
                qualifiedRepaid: a.qualifiedRepaid,
                dollarSecondsRepaid: a.dollarSecondsRepaid,
                backing: a.isRoot ? pool.backing(id) : a.delegatedIn,
                childrenDefaulted: a.childrenDefaulted,
                ageSeconds: block.timestamp - a.enrolledAt,
                unit: pool.UNIT()
            })
        );
    }

    function creditReport(uint256 id) external view returns (CreditReport memory r) {
        CreditPool.Agent memory a = pool.getAgent(id);
        uint256 b = a.isRoot ? pool.backing(id) : 0;
        r.enrolled = a.enrolledAt != 0;
        r.isRoot = a.isRoot;
        r.defaulted = a.defaulted;
        r.frozen = a.frozen;
        r.sponsor = a.sponsor;
        r.line = a.isRoot ? b : (a.defaulted ? 0 : a.delegatedIn);
        r.available = available(id);
        r.delegatedIn = a.delegatedIn;
        r.delegatedOut = a.delegatedOut;
        r.stake = b;
        r.principalOut = a.principalOut;
        r.activeLoans = a.activeLoans;
        r.loansRepaid = a.loansRepaid;
        r.volumeRepaid = a.volumeRepaid;
        r.feesPaid = a.feesPaid;
        r.qualifiedRepaid = a.qualifiedRepaid;
        r.dollarSecondsRepaid = a.dollarSecondsRepaid;
        r.childrenDefaulted = a.childrenDefaulted;
        r.enrolledAt = a.enrolledAt;
        r.lastBorrowAt = a.lastBorrowAt;
        r.lastRepayAt = a.lastRepayAt;
        r.score = _score(id, a);
    }
}
