// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title ScoreLib
/// @notice Credit-backed trust score, v1. Ported from Priors ScoreLib (f1eca46, MIT): the amount unit is a
///         parameter instead of a 6-decimal constant, and the recourse term (v1 only) is removed.
///
///         Score is in [0, 1000], a pure function of on-chain repayment records:
///           - dollar-days repaid (principal x holding time capped at term)  -> up to 400 points
///           - qualified loans repaid (held at least minScoreTerm)           -> up to 200 points
///           - backing at risk for this agent (line, or a root's stake)      -> up to 150 points
///           - age since enrollment                                          -> up to 150 points
///           - each vouched child that defaulted                             -> -75 points
///           - own default                                                   -> 0, always
library ScoreLib {
    struct Inputs {
        bool defaulted;
        uint256 qualifiedRepaid;
        uint256 dollarSecondsRepaid; // principal (asset units) x seconds
        uint256 backing; // asset units
        uint256 childrenDefaulted;
        uint256 ageSeconds;
        uint256 unit; // 10 ** asset decimals
    }

    function score(Inputs memory i) internal pure returns (uint256) {
        if (i.defaulted) return 0;
        uint256 dollarDays = i.dollarSecondsRepaid / 1 days;
        uint256 timePts = _min(400, dollarDays / (10 * i.unit)); // 1 pt per 10 units held for a day
        uint256 countPts = _min(200, i.qualifiedRepaid * 20);
        uint256 backingPts = _min(150, i.backing / (5 * i.unit)); // 1 pt per 5 units at risk
        uint256 agePts = _min(150, (i.ageSeconds / 1 days) * 2);
        uint256 positive = timePts + countPts + backingPts + agePts;
        uint256 penalty = i.childrenDefaulted * 75;
        if (penalty >= positive) return 0;
        uint256 s = positive - penalty;
        return s > 1000 ? 1000 : s;
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
