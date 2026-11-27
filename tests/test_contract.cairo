// SPDX-License-Identifier: MIT
//! snforge test suite for the modular `stakeholder_governance_modular` package.
//!
//! Entry points match the current contract interface:
//!   Selection: create_stake, unstake_stake, request_evaluation, apply_to_evaluation,
//!              advance_evaluation, commit_vote(eval, stake, hash),
//!              reveal_vote(eval, stake, score, salt), finalize_evaluation,
//!              claim_juror_reward(eval, stake)
//!   AdminTimelock: propose_set_* / execute_set_* (per-parameter entry points)

use core::poseidon::poseidon_hash_span;
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global, start_cheat_caller_address, start_mock_call,
    stop_cheat_caller_address,
};
use stakeholder_governance_modular::constants::{
    PHASE_COMMIT, PHASE_DISMISSED, PHASE_DRAWING, PHASE_SLASH,
};
use stakeholder_governance_modular::interfaces::iadmin_timelock::{
    IAdminTimelockDispatcher, IAdminTimelockDispatcherTrait,
};
use stakeholder_governance_modular::interfaces::iconviction_token::{
    IConvictionTokenDispatcher, IConvictionTokenDispatcherTrait,
};
use stakeholder_governance_modular::interfaces::igovernance::{
    IGovernanceDispatcher, IGovernanceDispatcherTrait,
};
use stakeholder_governance_modular::interfaces::iselection::{
    ISelectionDispatcher, ISelectionDispatcherTrait,
};
use starknet::ContractAddress;

// ////////////////////////////////////////////////////////////////
//                         SHARED TEST CONSTANTS
// ////////////////////////////////////////////////////////////////

const ONE: u256 = 1_000_000_000_000_000_000;
const BOND: u256 = 50 * ONE;
const DEPOSIT: u256 = 10 * ONE;
const THRESHOLD: u256 = 1_000_000_000;
const REWARD_MULT: u256 = 100 * ONE;
const MINI_REWARD_MULT: u256 = 10 * ONE;
const STAKE: u256 = 100 * ONE;
const FUND: u256 = 1_000 * ONE;

const T0: u64 = 1_000_000;
const COMMIT_DURATION: u64 = 259_200;
const REVEAL_DURATION: u64 = 259_200;
const COMMIT_PHASE_TS: u64 = T0 + 100;
const REVEAL_PHASE_TS: u64 = T0 + COMMIT_DURATION + 1;
const FINALIZE_TS: u64 = T0 + COMMIT_DURATION + REVEAL_DURATION + 1;
const TIMELOCK_DURATION: u64 = 259_200;
const UPGRADE_TIMELOCK_DURATION: u64 = 604_800;
const PROPOSAL_VOTING_PERIOD: u64 = 604_800;
const MONTH_SECONDS: u64 = 2_592_000;

// ////////////////////////////////////////////////////////////////
//                             TEST FIXTURE
// ////////////////////////////////////////////////////////////////

#[derive(Copy, Drop)]
struct Fixture {
    token: ContractAddress,
    selection: ContractAddress,
    governance: ContractAddress,
    timelock: ContractAddress,
}

fn admin() -> ContractAddress {
    'admin'.try_into().unwrap()
}
fn whale() -> ContractAddress {
    'whale'.try_into().unwrap()
}
fn juror() -> ContractAddress {
    'juror'.try_into().unwrap()
}
fn candidate() -> ContractAddress {
    'candidate'.try_into().unwrap()
}
fn creator() -> ContractAddress {
    'creator'.try_into().unwrap()
}
fn funding_wallet() -> ContractAddress {
    'funding_wallet'.try_into().unwrap()
}
fn vrf_provider() -> ContractAddress {
    'vrf_provider'.try_into().unwrap()
}

fn tok_disp(fx: Fixture) -> IERC20Dispatcher {
    IERC20Dispatcher { contract_address: fx.token }
}
fn ctok_disp(fx: Fixture) -> IConvictionTokenDispatcher {
    IConvictionTokenDispatcher { contract_address: fx.token }
}
fn sel_disp(fx: Fixture) -> ISelectionDispatcher {
    ISelectionDispatcher { contract_address: fx.selection }
}
fn gov_disp(fx: Fixture) -> IGovernanceDispatcher {
    IGovernanceDispatcher { contract_address: fx.governance }
}
fn atl_disp(fx: Fixture) -> IAdminTimelockDispatcher {
    IAdminTimelockDispatcher { contract_address: fx.timelock }
}

fn cheat1(target: ContractAddress, caller: ContractAddress) {
    cheat_caller_address(target, caller, CheatSpan::TargetCalls(1));
}

fn deploy(threshold: u256, reward_multiplier: u256, mini_reward_multiplier: u256) -> Fixture {
    // ConvictionToken
    let token_class = declare("ConvictionToken").unwrap().contract_class();
    let mut calldata: Array<felt252> = array![];
    calldata.append(admin().into());
    let name: ByteArray = "ConvictionToken";
    let symbol: ByteArray = "STK";
    name.serialize(ref calldata);
    symbol.serialize(ref calldata);
    calldata.append(whale().into());
    let (token, _) = token_class.deploy(@calldata).unwrap();

    // Governance
    let gov_class = declare("Governance").unwrap().contract_class();
    let mut calldata: Array<felt252> = array![];
    calldata.append(admin().into());
    calldata.append(token.into());
    (DEPOSIT).serialize(ref calldata);
    threshold.serialize(ref calldata);
    reward_multiplier.serialize(ref calldata);
    mini_reward_multiplier.serialize(ref calldata);
    let (governance, _) = gov_class.deploy(@calldata).unwrap();

    // Selection
    let sel_class = declare("Selection").unwrap().contract_class();
    let mut calldata: Array<felt252> = array![];
    calldata.append(admin().into());
    calldata.append(token.into());
    calldata.append(governance.into());
    calldata.append(vrf_provider().into());
    (BOND).serialize(ref calldata);
    let (selection, _) = sel_class.deploy(@calldata).unwrap();

    // Wire custody graph
    cheat1(token, admin());
    IConvictionTokenDispatcher { contract_address: token }
        .execute_set_modules(selection, governance);
    cheat1(governance, admin());
    IGovernanceDispatcher { contract_address: governance }.execute_set_selection(selection);

    // AdminTimelock
    let atl_class = declare("AdminTimelock").unwrap().contract_class();
    let mut calldata: Array<felt252> = array![];
    calldata.append(admin().into());
    calldata.append(token.into());
    calldata.append(selection.into());
    calldata.append(governance.into());
    let (timelock, _) = atl_class.deploy(@calldata).unwrap();

    // Wire custody graph (while deployer is still admin)
    cheat1(token, admin());
    IConvictionTokenDispatcher { contract_address: token }
        .execute_set_modules(selection, governance);
    cheat1(governance, admin());
    IGovernanceDispatcher { contract_address: governance }.execute_set_selection(selection);

    // Hand admin authority to timelock
    cheat1(token, admin());
    IConvictionTokenDispatcher { contract_address: token }.execute_set_admin(timelock);
    cheat1(selection, admin());
    ISelectionDispatcher { contract_address: selection }.execute_set_admin(timelock);
    cheat1(governance, admin());
    IGovernanceDispatcher { contract_address: governance }.execute_set_admin(timelock);

    // Deterministic VRF
    start_mock_call::<felt252>(vrf_provider(), selector!("consume_random"), 0x1234abcd);

    Fixture { token, selection, governance, timelock }
}

fn fund(fx: Fixture, to: ContractAddress, amount: u256) {
    cheat1(fx.token, whale());
    tok_disp(fx).transfer(to, amount);
}

fn stake_juror(fx: Fixture) -> u256 {
    cheat1(fx.token, juror());
    tok_disp(fx).approve(juror(), STAKE);
    start_cheat_caller_address(fx.selection, juror());
    sel_disp(fx).create_stake(STAKE)
}

fn juror_address(index: u32) -> ContractAddress {
    let raw: felt252 = (index + 1_000).into();
    raw.try_into().unwrap()
}

fn request_evaluation(fx: Fixture) -> u256 {
    cheat1(fx.token, candidate());
    tok_disp(fx).approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    sel_disp(fx).request_evaluation("evidence")
}

fn commit_and_reveal(fx: Fixture, dispute_id: u256, stake_id: u256, score: i8) {
    let salt: felt252 = 0xbeef;
    let mut hash_input: Array<felt252> = array![];
    // must mirror Selection::_compute_commit_hash: (evaluation, stake, juror, score, salt)
    hash_input.append(dispute_id.try_into().unwrap());
    hash_input.append(stake_id.try_into().unwrap());
    hash_input.append(juror().try_into().unwrap());
    hash_input.append(score.into());
    hash_input.append(salt);
    let commit_hash = poseidon_hash_span(hash_input.span());
    start_cheat_caller_address(fx.selection, juror());
    sel_disp(fx).commit_vote(dispute_id, stake_id, commit_hash);

    // Advance COMMIT -> REVEAL at the commit deadline (sets reveal_deadline)
    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1 + COMMIT_DURATION);
    sel_disp(fx).advance_evaluation(dispute_id);

    sel_disp(fx).reveal_vote(dispute_id, stake_id, score, salt);
}

fn finalize(fx: Fixture, dispute_id: u256) {
    const APPLY_DURATION: u64 = 259_200;
    const SLASHING_DURATION: u64 = 43_200;
    start_cheat_block_timestamp_global(
        T0 + APPLY_DURATION + 1 + COMMIT_DURATION + REVEAL_DURATION + 1,
    );
    sel_disp(fx).advance_evaluation(dispute_id); // REVEAL -> SLASH
    start_cheat_block_timestamp_global(
        T0 + APPLY_DURATION + 1 + COMMIT_DURATION + REVEAL_DURATION + 1 + SLASHING_DURATION,
    );
    sel_disp(fx).finalize_evaluation(dispute_id);
}

fn evaluate(fx: Fixture, score: i8) -> u256 {
    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 16);
    fund(fx, candidate(), FUND);
    fund(fx, creator(), FUND);

    // Create 15 stakes from juror (meets min_stake_ids_per_evaluation = 15)
    cheat1(fx.token, juror());
    tok_disp(fx).approve(juror(), STAKE * 15);
    start_cheat_caller_address(fx.selection, juror());
    let mut stake_ids: Array<u256> = array![];
    let mut i: u32 = 0;
    loop {
        if i >= 15 {
            break;
        }
        let sid = sel_disp(fx).create_stake(STAKE);
        stake_ids.append(sid);
        i += 1;
    }

    let dispute_id = request_evaluation(fx);

    // Apply all 15 stakes to the evaluation (as juror, the stake owner)
    start_cheat_caller_address(fx.selection, juror());
    let mut j: u32 = 0;
    loop {
        if j >= 15 {
            break;
        }
        sel_disp(fx).apply_to_evaluation(dispute_id, *stake_ids.at(j));
        j += 1;
    }

    // Advance past apply deadline -> DRAWING
    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel_disp(fx).advance_evaluation(dispute_id);

    // Draw jurors -> auto-advances to COMMIT
    sel_disp(fx).draw_jurors(dispute_id);

    // Commit with the juror's first stake
    commit_and_reveal(fx, dispute_id, *stake_ids.at(0), score);

    // Finalize
    finalize(fx, dispute_id);
    dispute_id
}

fn create_proposal(fx: Fixture, wallet: ContractAddress, evidence: ByteArray) -> u256 {
    cheat1(fx.token, creator());
    tok_disp(fx).approve(creator(), DEPOSIT);
    start_cheat_caller_address(fx.governance, creator());
    gov_disp(fx).create_proposal(wallet, evidence)
}

// ////////////////////////////////////////////////////////////////
//              RETIRED STAKE BEHAVIOR (unstake_stake)
// ////////////////////////////////////////////////////////////////

#[test]
fn test_unstake_full_marks_stake_retired() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE);
    start_cheat_caller_address(fx.selection, juror());
    let stake_id = sel.create_stake(STAKE);

    start_cheat_caller_address(fx.selection, juror());
    sel.unstake_stake(stake_id, STAKE);

    let stake = sel.get_stake(stake_id);
    assert_eq!(stake.amount, 0);
    assert(stake.owner == juror(), 'owner should remain');
}

#[test]
fn test_unstake_partial_does_not_retire() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE);
    start_cheat_caller_address(fx.selection, juror());
    let stake_id = sel.create_stake(STAKE);

    let half = STAKE / 2;
    start_cheat_caller_address(fx.selection, juror());
    sel.unstake_stake(stake_id, half);

    let stake = sel.get_stake(stake_id);
    assert(stake.amount == half, 'stake amount should be half');
}

#[test]
#[should_panic(expected: ('StakeRetired',))]
fn test_retired_stake_cannot_apply_to_evaluation() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE);
    start_cheat_caller_address(fx.selection, juror());
    let stake_id = sel.create_stake(STAKE);

    start_cheat_caller_address(fx.selection, juror());
    sel.unstake_stake(stake_id, STAKE);

    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let evaluation_id = sel.request_evaluation("evidence");

    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(evaluation_id, stake_id);
}

// ////////////////////////////////////////////////////////////////
//              DISMISSAL GAS (many applied stakes)
// ////////////////////////////////////////////////////////////////

#[test]
fn test_dismissal_gas_many_applied_stakes() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);

    const JUROR_COUNT: u32 = 100;

    let mut stake_ids: Array<u256> = array![];
    let mut index: u32 = 0;
    loop {
        if index >= JUROR_COUNT {
            break;
        }
        let address = juror_address(index);
        fund(fx, address, FUND);
        cheat1(fx.token, address);
        tok.approve(address, STAKE);
        start_cheat_caller_address(fx.selection, address);
        let sid = sel.create_stake(STAKE);
        stake_ids.append(sid);
        index += 1;
    }

    fund(fx, candidate(), FUND);
    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let evaluation_id = sel.request_evaluation("gas dismissal evidence");

    let mut i: u32 = 0;
    loop {
        if i >= JUROR_COUNT {
            break;
        }
        start_cheat_caller_address(fx.selection, juror_address(i));
        sel.apply_to_evaluation(evaluation_id, *stake_ids.at(i));
        i += 1;
    }

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(evaluation_id);

    const DRAW_DURATION: u64 = 43_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + DRAW_DURATION + 1);
    sel.advance_evaluation(evaluation_id);

    let e = sel.get_evaluation(evaluation_id);
    assert(e.phase == 6, 'evaluation should be dismissed');
}

// ////////////////////////////////////////////////////////////////
//    M-3: FENWICK SLOT RECYCLING + REQUESTER CANCEL
// ////////////////////////////////////////////////////////////////

/// Removing a stake reclaims its Fenwick leaf slot and the next apply reuses
/// it (LIFO), so apply/remove cycling no longer burns the 10,000 slots.
#[test]
fn test_fenwick_slot_reuse_after_removal() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 8);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 3);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let c = sel.create_stake(STAKE);

    let dispute_id = request_evaluation(fx);

    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id, a);
    sel.apply_to_evaluation(dispute_id, b);
    sel.apply_to_evaluation(dispute_id, c);
    assert(sel.get_evaluation_stake_index(dispute_id, a) == 1, 'slot a');
    assert(sel.get_evaluation_stake_index(dispute_id, b) == 2, 'slot b');
    assert(sel.get_evaluation_stake_index(dispute_id, c) == 3, 'slot c');

    // remove b -> its slot must be recycled for the next apply
    sel.remove_from_evaluation(dispute_id, b);
    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE);
    let d = sel.create_stake(STAKE);
    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id, d);
    assert(sel.get_evaluation_stake_index(dispute_id, d) == 2, 'slot not recycled');

    // LIFO: removing a pushes slot 1 on top of the stack
    sel.remove_from_evaluation(dispute_id, a);
    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE);
    start_cheat_caller_address(fx.selection, juror());
    let f = sel.create_stake(STAKE);
    start_cheat_caller_address(fx.selection, juror());
    let f_sid = f;
    sel.apply_to_evaluation(dispute_id, f_sid);
    assert(sel.get_evaluation_stake_index(dispute_id, f_sid) == 1, 'LIFO reuse order');
}

/// When `applied_count < min_stake_ids`, advance would extend the deadline
/// forever; the requester cancels instead: phase dismissed, bond refunded,
/// active-evaluation slot cleared, cooldown started. Applied stakes are
/// released by owners through the regular remove path.
#[test]
fn test_requester_cancel_refunds_and_unlocks() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 2);
    fund(fx, candidate(), FUND);

    let sid = stake_juror(fx);
    let bond_before = tok.balance_of(candidate());

    let dispute_id = request_evaluation(fx);

    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id, sid);
    assert(sel.get_stake_evaluation_count(sid) == 1, 'stake should be locked');

    start_cheat_caller_address(fx.selection, candidate());
    sel.cancel_evaluation(dispute_id);

    let e = sel.get_evaluation(dispute_id);
    assert(e.phase == PHASE_DISMISSED, 'phase should be dismissed');
    assert(tok.balance_of(candidate()) == bond_before, 'bond not refunded');
    assert(sel.get_last_evaluation_finalized(candidate()) > 0, 'cooldown not set');
    assert(sel.get_active_evaluation_for_candidate(candidate()) == 0, 'active not cleared');

    // the applied stake is released by its owner via the existing path
    start_cheat_caller_address(fx.selection, juror());
    sel.remove_from_evaluation(dispute_id, sid);
    assert(sel.get_stake_evaluation_count(sid) == 0, 'stake still locked');

    // with the slot recycled, the stake can be re-applied to a new evaluation
    // (new eval needed because this one is terminal)
    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let cd = sel.get_evaluation_cooldown();
    start_cheat_block_timestamp_global(T0 + cd + 1);
    let dispute2 = sel.request_evaluation("evidence 2");
    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute2, sid);
    assert(sel.get_stake_evaluation_count(sid) == 1, 're-apply failed');
}

#[test]
#[should_panic(expected: ('NotRequester',))]
fn test_cancel_by_other_address_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, candidate(), FUND);
    let dispute_id = request_evaluation(fx);

    start_cheat_caller_address(fx.selection, juror());
    sel.cancel_evaluation(dispute_id);
}

#[test]
#[should_panic(expected: ('NotApplyingPhase',))]
fn test_cancel_in_drawing_phase_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let atl = atl_disp(fx);

    // timelock-config so reaching DRAWING needs only one applied stake
    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_min_stake_ids(1);
    start_cheat_block_timestamp_global(T0 + TIMELOCK_DURATION + 1);
    atl.execute_set_min_stake_ids();
    assert(sel.get_min_stake_ids() == 1, 'min ids not applied');

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);
    fund(fx, candidate(), FUND);

    let sid = stake_juror(fx);
    let dispute_id = request_evaluation(fx);

    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id, sid);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id); // -> DRAWING
    let e = sel.get_evaluation(dispute_id);
    assert(e.phase == PHASE_DRAWING, 'expected DRAWING');

    start_cheat_caller_address(fx.selection, juror());
    sel.cancel_evaluation(dispute_id);
}

#[test]
#[should_panic(expected: ('NotApplyingPhase',))]
fn test_cancel_twice_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, candidate(), FUND);
    let dispute_id = request_evaluation(fx);

    start_cheat_caller_address(fx.selection, candidate());
    sel.cancel_evaluation(dispute_id);
    // second cancel fails the phase assert (already dismissed)
    sel.cancel_evaluation(dispute_id);
}

// ////////////////////////////////////////////////////////////////
//      M-1: REWARD POOL SNAPSHOT (source flip + late slashes)
// ////////////////////////////////////////////////////////////////

/// Commit hash must mirror Selection::_compute_commit_hash:
/// (evaluation, stake, juror, score, salt)
fn commit_hash_for(dispute_id: u256, stake_id: u256, score: i8) -> felt252 {
    let salt: felt252 = 0xbeef;
    let mut hash_input: Array<felt252> = array![];
    hash_input.append(dispute_id.try_into().unwrap());
    hash_input.append(stake_id.try_into().unwrap());
    hash_input.append(juror().try_into().unwrap());
    hash_input.append(score.into());
    hash_input.append(salt);
    poseidon_hash_span(hash_input.span())
}

/// Timelock-configures the minimum applied stakes and drawn jurors for a
/// small deterministic jury.
fn configure_small_jury(fx: Fixture, min_ids: u32, min_jurors: u32) {
    let atl = atl_disp(fx);
    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_min_stake_ids(min_ids);
    atl.propose_set_min_jurors(min_jurors);
    start_cheat_block_timestamp_global(T0 + TIMELOCK_DURATION + 1);
    atl.execute_set_min_stake_ids();
    atl.execute_set_min_jurors();
}

/// Applies every stake of `stake_ids` to `dispute_id` as juror().
fn apply_all(fx: Fixture, dispute_id: u256, stake_ids: @Array<u256>) {
    let sel = sel_disp(fx);
    start_cheat_caller_address(fx.selection, juror());
    let mut i: u32 = 0;
    loop {
        if i >= stake_ids.len() {
            break;
        }
        sel.apply_to_evaluation(dispute_id, *stake_ids.at(i));
        i += 1;
    }
}

/// Reveals all `stake_ids` with their matching scores in order, as juror().
fn reveal_all(fx: Fixture, dispute_id: u256, stake_ids: @Array<u256>, scores: @Array<i8>) {
    let sel = sel_disp(fx);
    assert(scores.len() == stake_ids.len(), 'score count mismatch');
    start_cheat_caller_address(fx.selection, juror());
    let mut i: u32 = 0;
    loop {
        if i >= stake_ids.len() {
            break;
        }
        let sid = *stake_ids.at(i);
        sel.commit_vote(dispute_id, sid, commit_hash_for(dispute_id, sid, *scores.at(i)));
        i += 1;
    }

    // COMMIT -> REVEAL at the commit deadline
    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1 + COMMIT_DURATION);
    sel.advance_evaluation(dispute_id);

    let salt: felt252 = 0xbeef;
    start_cheat_caller_address(fx.selection, juror());
    i = 0;
    loop {
        if i >= stake_ids.len() {
            break;
        }
        sel.reveal_vote(dispute_id, *stake_ids.at(i), *scores.at(i), salt);
        i += 1;
    }
}

/// A post-finalization late slash (permissionless path) must NOT flip the
/// claim source: pool stays zero, the coherent juror still mints from budget.
#[test]
fn test_late_slash_keeps_budget_mode_intact() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 2, 2);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 4);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 2);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let mut stake_ids: Array<u256> = array![a, b];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id); // -> DRAWING
    sel.draw_jurors(dispute_id); // both drawn -> COMMIT

    // a reveals coherently; b keeps silent
    let one_only: Array<u256> = array![a];
    let one_score: Array<i8> = array![1];
    reveal_all(fx, dispute_id, @one_only, @one_score);
    finalize(fx, dispute_id);

    let e = sel.get_evaluation(dispute_id);
    assert(e.final_score == 1, 'score should be 1');
    assert(e.reward_from_budget, 'expected budget mode');
    assert(e.reward_pool == 0, 'reward pool should be zero');

    // the profit-seeking late slash by a third party
    start_cheat_caller_address(fx.selection, creator());
    sel.slash_non_revealer(dispute_id, b);

    let late_e = sel.get_evaluation(dispute_id);
    assert(late_e.slash_pool == 0, 'late slash cant touch pool');
    assert(sel.get_stake(b).amount < STAKE, 'stake should have been slashed');

    // the coherent juror's claim still mints from the budget
    let share = sel.get_juror_reward_amount(); // tc == 1
    let bal_before = tok.balance_of(juror());
    start_cheat_caller_address(fx.selection, juror());
    sel.claim_juror_reward(dispute_id, a);
    assert(tok.balance_of(juror()) == bal_before + share, 'claim must mint from budget');
}

/// With an incoherent reveal, finalization feeds the pool and coherent claims
/// are released out of escrow in the exact amounts sized from the pool.
#[test]
fn test_pool_mode_claim_released_from_pool() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 3, 3);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 8);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 3);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let c = sel.create_stake(STAKE);
    let stake_ids: Array<u256> = array![a, b, c];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id); // -> DRAWING
    sel.draw_jurors(dispute_id); // all drawn -> COMMIT

    // trimmed mean of (1, 1, -3): the -3 is filtered as stdev outlier,
    // final 1; coherence band 1 -> a, b coherent, c incoherent (3000 bps)
    let scores: Array<i8> = array![1, 1, -3];
    reveal_all(fx, dispute_id, @stake_ids, @scores);
    finalize(fx, dispute_id);

    let e = sel.get_evaluation(dispute_id);
    assert(e.final_score == 1, 'score should be 1');
    assert(!e.reward_from_budget, 'expected pool mode');
    let expected_pool = STAKE * 3000 / 10_000; // default incoherence slash bps
    assert(e.reward_pool == expected_pool, 'pool holds the coherent slash');
    assert(sel.get_stake(c).amount == STAKE - expected_pool, 'incoherent stake slashed');

    // each coherent claim releases exactly reward_pool / tc from escrow
    let share = expected_pool / 2;
    let bal_before = tok.balance_of(juror());
    start_cheat_caller_address(fx.selection, juror());
    sel.claim_juror_reward(dispute_id, a);
    sel.claim_juror_reward(dispute_id, b);
    assert(tok.balance_of(juror()) == bal_before + share * 2, 'pool shares not released');
}

/// A negative-score bond is folded into the pool BEFORE the reward snapshot,
/// so the slashed bond backs the coherent shares (previously it grew
/// `slash_pool` after the shares were sized).
#[test]
fn test_negative_bond_backs_pool_shares() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 3, 3);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 8);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 3);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let c = sel.create_stake(STAKE);
    let stake_ids: Array<u256> = array![a, b, c];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id);
    sel.draw_jurors(dispute_id);

    // trimmed mean of (-1, -1, 2): 2 is the stdev outlier -> final -1;
    // coherence band 1 -> a, b coherent, c incoherent. Bond is slashed
    // into the pool (negative score) together with the incoherence slash.
    let scores: Array<i8> = array![-1, -1, 2];
    reveal_all(fx, dispute_id, @stake_ids, @scores);
    finalize(fx, dispute_id);

    let e = sel.get_evaluation(dispute_id);
    assert(e.final_score == -1, 'score should be -1');
    assert(!e.reward_from_budget, 'expected pool mode');
    let incoh_slash = STAKE * 3000 / 10_000;
    let expected_pool = incoh_slash + BOND;
    assert(e.reward_pool == expected_pool, 'bond must back the pool shares');
    assert(sel.get_stake(c).amount == STAKE - incoh_slash, 'incoherent stake slashed');

    // coherent claims release the shares sized against the full pool
    let share = expected_pool / 2;
    let bal_before = tok.balance_of(juror());
    start_cheat_caller_address(fx.selection, juror());
    sel.claim_juror_reward(dispute_id, a);
    sel.claim_juror_reward(dispute_id, b);
    assert(tok.balance_of(juror()) == bal_before + share * 2, 'pool shares not released');
}

#[test]
#[should_panic(expected: ('AlreadyClaimed',))]
fn test_claim_juror_reward_twice_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 2, 2);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 4);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 2);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let stake_ids: Array<u256> = array![a, b];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id);
    sel.draw_jurors(dispute_id);

    let one_only: Array<u256> = array![a];
    let one_score: Array<i8> = array![1];
    reveal_all(fx, dispute_id, @one_only, @one_score);
    finalize(fx, dispute_id);

    start_cheat_caller_address(fx.selection, juror());
    sel.claim_juror_reward(dispute_id, a);
    sel.claim_juror_reward(dispute_id, a);
}

// ////////////////////////////////////////////////////////////////
//   M-5: FINALIZE DECOUPLING (grant claim + bond pull) + WIRING
// ////////////////////////////////////////////////////////////////

/// Deployment wiring sanity: every module pointer the finalize decoupling
/// relies on must be set correctly, or grants/bond pulls would revert
/// (retryable after a timelock repair).
#[test]
fn test_deployment_module_wiring() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);

    // the custody hub must accept both modules
    let (token_selection, token_governance) = ctok_disp(fx).get_modules();
    assert(token_selection == fx.selection, 'token selection module unset');
    assert(token_governance == fx.governance, 'token governance module unset');

    // the governance module must accept selection as its grant minter
    assert(gov_disp(fx).get_selection() == fx.selection, 'governance selection unset');

    // module ownership handed to timelock at deploy time
    assert(ctok_disp(fx).get_admin() == fx.timelock, 'token admin not timelock');
}

/// Positive-score finalize no longer mints or releases inline (M-5): the
/// grant and the bond become retryable pulls.
#[test]
fn test_finalize_grant_claim_and_bond_pull() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let gov = gov_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 2, 2);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 4);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 2);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let stake_ids: Array<u256> = array![a, b];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id);
    sel.draw_jurors(dispute_id);

    let scores: Array<i8> = array![1, 1];
    reveal_all(fx, dispute_id, @stake_ids, @scores);
    finalize(fx, dispute_id);

    let e = sel.get_evaluation(dispute_id);
    let grant = e.governance_tokens_minted;
    assert(grant > 0, 'expected a positive grant');
    assert(!e.grant_claimed, 'grant should start unclaimed');
    assert(!e.bond_settled, 'bond pending pull');
    assert(gov.governance_balance(candidate()) == 0, 'no mint at finalize');
    assert(tok.balance_of(candidate()) == FUND - BOND, 'no auto bond release');

    // permissionless grant claim (a keeper can drive it)
    start_cheat_caller_address(fx.selection, creator());
    sel.claim_governance_grant(dispute_id);
    assert(gov.governance_balance(candidate()) == grant, 'grant not minted');
    assert(sel.get_evaluation(dispute_id).grant_claimed, 'grant flag not set');

    // requester pulls the bond
    let bal_before = tok.balance_of(candidate());
    start_cheat_caller_address(fx.selection, candidate());
    sel.unstake_bond(dispute_id);
    assert(tok.balance_of(candidate()) == bal_before + BOND, 'bond not pulled');
    assert(sel.get_evaluation(dispute_id).bond_settled, 'bond flag not set');
}

#[test]
#[should_panic(expected: ('GrantAlreadyClaimed',))]
fn test_claim_governance_grant_twice_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 2, 2);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 4);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 2);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let stake_ids: Array<u256> = array![a, b];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id);
    sel.draw_jurors(dispute_id);

    let scores: Array<i8> = array![1, 1];
    reveal_all(fx, dispute_id, @stake_ids, @scores);
    finalize(fx, dispute_id);

    start_cheat_caller_address(fx.selection, candidate());
    sel.claim_governance_grant(dispute_id);
    sel.claim_governance_grant(dispute_id);
}

#[test]
#[should_panic(expected: ('BondAlreadySettled',))]
fn test_unstake_bond_twice_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    configure_small_jury(fx, 2, 2);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 4);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 2);
    start_cheat_caller_address(fx.selection, juror());
    let a = sel.create_stake(STAKE);
    let b = sel.create_stake(STAKE);
    let stake_ids: Array<u256> = array![a, b];

    let dispute_id = request_evaluation(fx);
    apply_all(fx, dispute_id, @stake_ids);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id);
    sel.draw_jurors(dispute_id);

    let scores: Array<i8> = array![1, 1];
    reveal_all(fx, dispute_id, @stake_ids, @scores);
    finalize(fx, dispute_id);

    start_cheat_caller_address(fx.selection, candidate());
    sel.unstake_bond(dispute_id);
    sel.unstake_bond(dispute_id);
}

// ////////////////////////////////////////////////////////////////
//              EVALUATION FLOW (zero reveal - bond refund)
// ////////////////////////////////////////////////////////////////

#[test]
fn test_zero_reveal_refunds_bond() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let gov = gov_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 16);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 15);
    start_cheat_caller_address(fx.selection, juror());
    let mut stake_ids: Array<u256> = array![];
    let mut i: u32 = 0;
    loop {
        if i >= 15 {
            break;
        }
        let sid = sel_disp(fx).create_stake(STAKE);
        stake_ids.append(sid);
        i += 1;
    }

    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let dispute_id = sel_disp(fx).request_evaluation("evidence");

    start_cheat_caller_address(fx.selection, juror());
    let mut j: u32 = 0;
    loop {
        if j >= 15 {
            break;
        }
        sel_disp(fx).apply_to_evaluation(dispute_id, *stake_ids.at(j));
        j += 1;
    }

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel_disp(fx).advance_evaluation(dispute_id);

    // Draw jurors -> advances to COMMIT
    sel_disp(fx).draw_jurors(dispute_id);

    // Advance past commit deadline -> transitions to REVEAL (sets reveal_deadline)
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1 + COMMIT_DURATION + 1);
    sel_disp(fx).advance_evaluation(dispute_id);

    // Advance past reveal deadline -> enter the SLASH phase
    start_cheat_block_timestamp_global(
        T0 + APPLY_DURATION + 1 + COMMIT_DURATION + 1 + REVEAL_DURATION + 1,
    );
    sel_disp(fx).advance_evaluation(dispute_id);

    // wait out the slash window -> eligible for finalization
    const SLASHING_DURATION: u64 = 43_200;
    start_cheat_block_timestamp_global(
        T0 + APPLY_DURATION + 1 + COMMIT_DURATION + 1 + REVEAL_DURATION + 1 + SLASHING_DURATION,
    );
    sel_disp(fx).finalize_evaluation(dispute_id);

    let d = sel.get_dispute(dispute_id);
    // zero-reveal finalize no longer releases the bond inline: it becomes a
    // retryable requester pull (M-5 decoupling)
    assert(d.final_score == 0, 'score should be neutral');
    assert(!d.bond_settled, 'bond should remain unset');
    assert(gov.governance_balance(candidate()) == 0, 'no gov for zero reveal');
    assert(tok.balance_of(candidate()) == FUND - BOND, 'bond not auto-released');

    start_cheat_caller_address(fx.selection, candidate());
    sel_disp(fx).unstake_bond(dispute_id);

    let d = sel.get_dispute(dispute_id);
    assert(d.bond_settled, 'bond settled after pull');
    assert(tok.balance_of(candidate()) == FUND, 'bond should be refunded');
}

// ////////////////////////////////////////////////////////////////
//              STAKE ID 0 SENTINEL (H-3)
// ////////////////////////////////////////////////////////////////

/// Stake IDs are 1-based so that 0 keeps its role as the "no stake" sentinel
/// in evaluation_index_to_stake. Regression: with 0-based IDs the first stake
/// could never be drawn (its leaf was read as an empty miss), its Fenwick
/// weight was never removed, and the redraw loop could spin until out of gas.
#[test]
fn test_first_stake_is_id_one_and_drawable() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let atl = atl_disp(fx);

    // Timelock-config: one applied stake and one juror suffice
    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_min_stake_ids(1);
    atl.propose_set_min_jurors(1);
    start_cheat_block_timestamp_global(T0 + TIMELOCK_DURATION + 1);
    atl.execute_set_min_stake_ids();
    atl.execute_set_min_jurors();
    assert(sel.get_min_stake_ids() == 1, 'min ids not applied');
    assert(sel.get_min_jurors() == 1, 'min jurors not applied');

    // The very first stake ever issued gets ID 1
    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);
    let sid = stake_juror(fx);
    assert(sid == 1, 'first stake id must be 1');

    // Single-stake evaluation -> DRAWING -> draw draws that lone juror
    fund(fx, candidate(), FUND);
    let dispute_id = request_evaluation(fx);

    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id, sid);

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel.advance_evaluation(dispute_id);

    sel.draw_jurors(dispute_id);

    let e = sel.get_evaluation(dispute_id);
    assert(e.drawn_count == 1, 'lone stake not drawn');
    assert(sel.get_is_stake_drawn(dispute_id, sid), 'drawn flag missing');
    assert(e.phase == PHASE_COMMIT, 'did not advance to commit');
}

#[test]
fn test_evaluation_bond_timelocked_change() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let atl = atl_disp(fx);

    assert(sel.get_evaluation_bond_amount() == BOND, 'default bond mismatch');

    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_evaluation_bond_amount(70 * ONE);

    start_cheat_block_timestamp_global(T0 + TIMELOCK_DURATION + 1);
    atl.execute_set_evaluation_bond_amount();

    assert(sel.get_evaluation_bond_amount() == 70 * ONE, 'bond updates after timelock');
}

#[test]
#[should_panic(expected: ('TimelockNotElapsed',))]
fn test_execute_param_change_before_timelock_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let atl = atl_disp(fx);

    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_evaluation_bond_amount(70 * ONE);

    start_cheat_block_timestamp_global(T0 + 100);
    atl.execute_set_evaluation_bond_amount();
}

// ////////////////////////////////////////////////////////////////
//              MINIMUM STAKE AMOUNT
// ////////////////////////////////////////////////////////////////

/// Verifies that staking below the minimum amount reverts.
#[test]
#[should_panic(expected: ('BelowMinStake',))]
fn test_stake_below_minimum_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);

    // Default min stake amount is 1 * ONE (1 token)
    let below_min = ONE / 100; // 0.01 token

    cheat1(fx.token, juror());
    tok.approve(juror(), below_min);
    start_cheat_caller_address(fx.selection, juror());
    sel_disp(fx).create_stake(below_min);
}

/// Verifies that staking exactly at the minimum amount succeeds.
#[test]
fn test_stake_at_minimum_succeeds() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), ONE);
    start_cheat_caller_address(fx.selection, juror());
    let stake_id = sel_disp(fx).create_stake(ONE);

    let stake = sel_disp(fx).get_stake(stake_id);
    assert(stake.amount > 0, 'stake amount should be positive');
}

/// Verifies that the minimum stake amount can be changed via timelock.
#[test]
fn test_stake_amount_timelocked_change() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let sel = sel_disp(fx);
    let atl = atl_disp(fx);

    let default_amount = sel.get_stake_amount();
    assert(default_amount != 0, 'default amount zero');

    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_stake_amount(10 * ONE);

    start_cheat_block_timestamp_global(T0 + TIMELOCK_DURATION + 1);
    atl.execute_set_stake_amount();

    let new_amount = sel.get_stake_amount();
    let one_u: u256 = ONE;
    assert(new_amount != one_u, 'new amount same old amount');
}

/// Verifies that staking below the new minimum reverts after timelock change.
#[test]
#[should_panic(expected: ('BelowMinStake',))]
fn test_stake_below_new_minimum_reverts() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let atl = atl_disp(fx);
    let tok = tok_disp(fx);

    // Raise min stake to 10 tokens
    start_cheat_block_timestamp_global(T0);
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_stake_amount(10 * ONE);
    start_cheat_block_timestamp_global(T0 + TIMELOCK_DURATION + 1);
    atl.execute_set_stake_amount();

    let sel = sel_disp(fx);
    let new_amount = sel.get_stake_amount();
    let one_u: u256 = ONE;
    assert(new_amount != one_u, 'new amount same old amount');

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND);

    // Try to stake 1 token (below new minimum of 10)
    cheat1(fx.token, juror());
    tok.approve(juror(), ONE);
    start_cheat_caller_address(fx.selection, juror());
    sel_disp(fx).create_stake(ONE);
}

/// M-4 regression: a commitment copied into another drawn stake cannot be
/// redeemed by that stake — the reveal preimage is bound to
/// (evaluation, stake, juror, score, salt). Two drawn stakes (picked via the
/// `get_is_stake_drawn` view) are committed by the same juror: the honest
/// stake with the correct preimage, the second with the identical raw
/// commitment value (the copy attack). The honest reveal succeeds; the copied
/// one reverts.
#[test]
#[should_panic(expected: ('HashMismatch',))]
fn test_copied_commitment_cannot_reveal() {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let tok = tok_disp(fx);
    let sel = sel_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 16);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 15);
    start_cheat_caller_address(fx.selection, juror());
    let mut stake_ids: Array<u256> = array![];
    let mut i: u32 = 0;
    loop {
        if i >= 15 {
            break;
        }
        let sid = sel_disp(fx).create_stake(STAKE);
        stake_ids.append(sid);
        i += 1;
    }

    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let dispute_id = sel_disp(fx).request_evaluation("evidence");

    start_cheat_caller_address(fx.selection, juror());
    let mut j: u32 = 0;
    loop {
        if j >= 15 {
            break;
        }
        sel_disp(fx).apply_to_evaluation(dispute_id, *stake_ids.at(j));
        j += 1;
    }

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel_disp(fx).advance_evaluation(dispute_id);

    // draws min_jurors and auto-advances to COMMIT
    sel_disp(fx).draw_jurors(dispute_id);

    // find two drawn stakes (mock VRF draws a fixed subset)
    let mut sid_a: u256 = 0;
    let mut sid_b: u256 = 0;
    let mut found: u32 = 0;
    let mut k: u32 = 0;
    loop {
        if found >= 2 || k >= 15 {
            break;
        }
        let sid = *stake_ids.at(k);
        if sel.get_is_stake_drawn(dispute_id, sid) {
            if found == 0 {
                sid_a = sid;
            } else {
                sid_b = sid;
            }
            found += 1;
        }
        k += 1;
    }
    assert(found == 2, 'need two drawn stakes');

    const SCORE: i8 = 3;
    const SALT: felt252 = 0xbeef;
    // honest commitment: exact preimage (evaluation, stake, juror, score, salt)
    let mut honest: Array<felt252> = array![];
    honest.append(dispute_id.try_into().unwrap());
    honest.append(sid_a.try_into().unwrap());
    honest.append(juror().try_into().unwrap());
    honest.append(SCORE.into());
    honest.append(SALT);
    let commit_hash = poseidon_hash_span(honest.span());

    start_cheat_caller_address(fx.selection, juror());
    sel.commit_vote(dispute_id, sid_a, commit_hash);
    // juror copies the raw commitment value into another drawn stake
    sel.commit_vote(dispute_id, sid_b, commit_hash);

    // Advance COMMIT -> REVEAL at the commit deadline (sets reveal_deadline)
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1 + COMMIT_DURATION);
    sel.advance_evaluation(dispute_id);

    sel.reveal_vote(dispute_id, sid_a, SCORE, SALT);

    // the copied commitment mechanically recycles the same score/salt...
    sel.reveal_vote(dispute_id, sid_b, SCORE, SALT);
}

// ////////////////////////////////////////////////////////////////
//   FINALIZED-EVALUATION PULL RELEASE + LIFETIME CAP (no auto cleanup)
// ////////////////////////////////////////////////////////////////

/// Drives one evaluation through APPLING -> DRAWING -> COMMIT -> REVEAL ->
/// SLASH (zero-score path, no reveals) and returns the fixture, the
/// evaluation id and the applied stake ids. Finalization is NOT executed.
fn drive_to_slash_window_end() -> (Fixture, u256, Array<u256>) {
    let fx = deploy(THRESHOLD, REWARD_MULT, MINI_REWARD_MULT);
    let tok = tok_disp(fx);

    start_cheat_block_timestamp_global(T0);
    fund(fx, juror(), FUND * 16);
    fund(fx, candidate(), FUND);

    cheat1(fx.token, juror());
    tok.approve(juror(), STAKE * 15);
    start_cheat_caller_address(fx.selection, juror());
    let mut stake_ids: Array<u256> = array![];
    let mut i: u32 = 0;
    loop {
        if i >= 15 {
            break;
        }
        let sid = sel_disp(fx).create_stake(STAKE);
        stake_ids.append(sid);
        i += 1;
    }

    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let dispute_id = sel_disp(fx).request_evaluation("evidence");

    start_cheat_caller_address(fx.selection, juror());
    let mut j: u32 = 0;
    loop {
        if j >= 15 {
            break;
        }
        sel_disp(fx).apply_to_evaluation(dispute_id, *stake_ids.at(j));
        j += 1;
    }

    const APPLY_DURATION: u64 = 259_200;
    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1);
    sel_disp(fx).advance_evaluation(dispute_id);

    sel_disp(fx).draw_jurors(dispute_id);

    start_cheat_block_timestamp_global(T0 + APPLY_DURATION + 1 + COMMIT_DURATION + 1);
    sel_disp(fx).advance_evaluation(dispute_id);

    start_cheat_block_timestamp_global(
        T0 + APPLY_DURATION + 1 + COMMIT_DURATION + 1 + REVEAL_DURATION + 1,
    );
    sel_disp(fx).advance_evaluation(dispute_id); // REVEAL -> SLASH

    (fx, dispute_id, stake_ids)
}

/// Finalizes after the slash window: drives to SLASH, waits out
/// `slashing_duration`, then executes finalize_evaluation.
fn drive_finalized_dispute() -> (Fixture, u256, Array<u256>) {
    const APPLY_DURATION: u64 = 259_200;
    const SLASHING_DURATION: u64 = 43_200;
    let (fx, dispute_id, stake_ids) = drive_to_slash_window_end();
    start_cheat_block_timestamp_global(
        T0 + APPLY_DURATION + 1 + COMMIT_DURATION + 1 + REVEAL_DURATION + 1 + SLASHING_DURATION,
    );
    sel_disp(fx).finalize_evaluation(dispute_id);
    (fx, dispute_id, stake_ids)
}

/// After finalize there is no auto-cleanup: the stake stays locked for this
/// evaluation until the owner pulls it, the pull counts toward the lifetime
/// finalized cap, and a full unstake then succeeds (stake retired).
#[test]
fn test_finalized_pull_releases_and_unlocks() {
    let (fx, dispute_id, stake_ids) = drive_finalized_dispute();
    let sel = sel_disp(fx);

    let sid0 = *stake_ids.at(0);

    // finalized but not yet pulled -> still locked
    assert(sel.get_stake_evaluation_count(sid0) == 1, 'still locked, not pulled');
    assert(sel.get_stake_finalized_count(sid0) == 0, 'lifetime counted too early');

    // owner pull from the FINALIZED evaluation
    start_cheat_caller_address(fx.selection, juror());
    sel.remove_from_evaluation(dispute_id, sid0);

    assert(sel.get_stake_evaluation_count(sid0) == 0, 'pull did not release');
    assert(sel.get_stake_finalized_count(sid0) == 1, 'lifetime not counted');

    // full unstake now succeeds and the stake is retired; note the pulled
    // stake may have been drawn-and-not-revealed, so the pull first enforced
    // the non-reveal slash -> unstake whatever amount remains
    let remaining = sel.get_stake(sid0).amount;
    sel.unstake_stake(sid0, remaining);
    let stake = sel.get_stake(sid0);
    assert(stake.retired, 'stake should be retired');
}

/// Double pull from the same finalized evaluation reverts.
#[test]
#[should_panic(expected: ('NotApplied',))]
fn test_finalized_double_pull_reverts() {
    let (fx, dispute_id, stake_ids) = drive_finalized_dispute();
    let sel = sel_disp(fx);

    start_cheat_caller_address(fx.selection, juror());
    let sid0 = *stake_ids.at(0);
    sel.remove_from_evaluation(dispute_id, sid0);
    sel.remove_from_evaluation(dispute_id, sid0);
}

/// With max_evaluations_per_stake = 1, one finalized participation is the
/// stake's lifetime limit: after the pull, applying again reverts even though
/// nothing is concurrently locked.
#[test]
#[should_panic(expected: ('StakeFinalizedLimitReached',))]
fn test_finalized_lifetime_cap_blocks_apply() {
    let (fx, dispute_id, stake_ids) = drive_finalized_dispute();
    let tok = tok_disp(fx);
    let atl = atl_disp(fx);
    let sel = sel_disp(fx);

    // clear the lingering caller cheat from the drive helper, else the
    // timelock's nested call into selection sees the wrong caller
    stop_cheat_caller_address(fx.selection);

    // shrink the (timelock-governed) cap to 1
    start_cheat_caller_address(fx.timelock, admin());
    atl.propose_set_max_evaluations_per_stake(1);
    let exec_ts = T0 + 259_200 + 1 + COMMIT_DURATION + 1 + REVEAL_DURATION + 1 + 43_200;
    start_cheat_block_timestamp_global(exec_ts + TIMELOCK_DURATION);
    atl.execute_set_max_evaluations_per_stake();
    assert(sel.get_max_evaluations_per_stake() == 1, 'cap not applied');

    // pull the stake out of the finalized evaluation: lifetime = 1
    start_cheat_caller_address(fx.selection, juror());
    let sid0 = *stake_ids.at(0);
    sel.remove_from_evaluation(dispute_id, sid0);
    assert(sel.get_stake_finalized_count(sid0) == 1, 'lifetime not counted');

    // new evaluation by the same candidate, after the cooldown
    const APPLY_DURATION: u64 = 259_200;
    const COOLDOWN: u64 = 5_184_000;
    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let ts2 = T0
        + APPLY_DURATION
        + 1
        + COMMIT_DURATION
        + 1
        + REVEAL_DURATION
        + 1
        + 43_200
        + COOLDOWN;
    start_cheat_block_timestamp_global(ts2);
    let dispute_id2 = sel_disp(fx).request_evaluation("evidence again");

    // the spent stake_id can never apply again
    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id2, sid0);
}

/// The required path after the cap: pull -> fully unstake -> restake -> the
/// NEW stake id has fresh counters and can apply again.
#[test]
fn test_restake_with_new_stake_id_succeeds() {
    let (fx, dispute_id, stake_ids) = drive_finalized_dispute();
    let sel = sel_disp(fx);
    let tok = tok_disp(fx);

    start_cheat_caller_address(fx.selection, juror());
    let sid0 = *stake_ids.at(0);
    sel.remove_from_evaluation(dispute_id, sid0);

    const APPLY_DURATION: u64 = 259_200;
    const COOLDOWN: u64 = 5_184_000;

    // fully unstake the spent stake id (a pulled drawn stake may carry the
    // enforced non-reveal slash, so unstake the remaining amount)
    let remaining = sel.get_stake(sid0).amount;
    sel.unstake_stake(sid0, remaining);
    let old = sel.get_stake(sid0);
    assert(old.retired, 'old stake should be retired');

    // restake as a brand new stake id
    tok.approve(juror(), STAKE);
    let new_sid = sel.create_stake(STAKE);
    assert(new_sid != sid0, 'stake id should differ');
    assert(sel.get_stake_finalized_count(new_sid) == 0, 'fresh lifetime not zero');

    // candidate re-requests after the cooldown and the new stake applies
    cheat1(fx.token, candidate());
    tok.approve(candidate(), BOND);
    start_cheat_caller_address(fx.selection, candidate());
    let ts2 = T0
        + APPLY_DURATION
        + 1
        + COMMIT_DURATION
        + 1
        + REVEAL_DURATION
        + 1
        + 43_200
        + COOLDOWN;
    start_cheat_block_timestamp_global(ts2);
    let dispute_id2 = sel_disp(fx).request_evaluation("evidence again");

    start_cheat_caller_address(fx.selection, juror());
    sel.apply_to_evaluation(dispute_id2, new_sid);

    assert(sel.get_stake_evaluation_count(new_sid) == 1, 'new stake not applied');
    assert(sel.get_stake_finalized_count(new_sid) == 0, 'lifetime polluted');
}

// ////////////////////////////////////////////////////////////////
//      H-2: SLASH PHASE + ENFORCED SLASH ON FINALIZED PULL
// ////////////////////////////////////////////////////////////////

/// Finalization is blocked until the slash window has elapsed.
#[test]
#[should_panic(expected: ('SlashingStillOpen',))]
fn test_finalize_before_slash_window_reverts() {
    let (fx, dispute_id, _stake_ids) = drive_to_slash_window_end();
    // we are inside the SLASH phase with the window still open
    sel_disp(fx).finalize_evaluation(dispute_id);
}

/// The reveal phase ends into a dedicated SLASH phase whose duration is
/// admin-configurable via the timelock; finalization resumes only after.
#[test]
fn test_reveal_advances_to_slash_phase() {
    let (fx, dispute_id, _stake_ids) = drive_to_slash_window_end();
    let eval = sel_disp(fx).get_evaluation(dispute_id);
    assert(eval.phase == PHASE_SLASH, 'expected SLASH phase');
    assert(eval.slash_deadline > eval.reveal_deadline, 'slash deadline not set');
}

/// A drawn juror that never reveals cannot dodge the slash by bundling
/// finalize + pull + unstake: the finalized pull executes the non-reveal
/// slash itself, then releases the stake.
#[test]
fn test_pull_enforces_non_reveal_slash() {
    let (fx, dispute_id, stake_ids) = drive_finalized_dispute();
    let sel = sel_disp(fx);

    // pick a drawn stake; nobody reported it yet (no keeper slash)
    let mut sid: u256 = 0;
    let mut k: u32 = 0;
    loop {
        if k >= 15 {
            break;
        }
        let cand = *stake_ids.at(k);
        if sel.get_is_stake_drawn(dispute_id, cand) {
            sid = cand;
            k += 1;
            break;
        }
        k += 1;
    }
    assert(sid != 0, 'no drawn stake found');
    assert(sel.get_stake_slashed_total(sid, dispute_id) == 0_u256, 'slashed too early');

    // the owner pulls straight into unstake (the 'multicall' path)
    start_cheat_caller_address(fx.selection, juror());
    sel.remove_from_evaluation(dispute_id, sid);

    // the pull executed the 30% (DEFAULT_SLASH_BPS) non-reveal slash
    let expected_slash = STAKE * (3_000_u256) / (10_000_u256);
    let stake = sel.get_stake(sid);
    assert(stake.amount == STAKE - expected_slash, 'slash not enforced on pull');
    assert(sel.get_stake_slashed_total(sid, dispute_id) == expected_slash, 'not recorded');

    // the remainder is now free to withdraw
    sel.unstake_stake(sid, stake.amount);
    assert(sel.get_stake(sid).retired, 'stake should be retired');
}
