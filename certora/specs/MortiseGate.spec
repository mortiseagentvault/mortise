// Properties of MortiseGate. Adapters, modules and tokens stay unresolved, so what they return (plans,
// proposals, balances) is arbitrary. Every vault's module table is VaultHarness, every adapter's rule
// list is RulesHarness; both start arbitrary.
//
// The checks inside an action are proved one call at a time through MortiseGateHarness, which runs the
// Gate's own check functions. The order in which execute and trigger run them is not proved here: the
// Prover cannot follow a whole action through _runAction, so the fork tests run those paths instead.
// Loops are unrolled three times: plans, rule lists and token lists of up to three entries are covered.

using VaultHarness as vh;
using RulesHarness as rh;

methods {
    function installed(address) external returns (bool) envfree;
    function epoch(address) external returns (uint256) envfree;
    function parentVault(address) external returns (address) envfree;
    function parentEpoch(address) external returns (uint256) envfree;
    function agentUntil(address, address) external returns (uint64) envfree;
    function isPaused(address) external returns (bool) envfree;
    function pauser(address) external returns (address) envfree;
    function isModule(address, address) external returns (bool) envfree;
    function canUse(address, address, address) external returns (bool) envfree;
    function isMarket(address, address, bytes32) external returns (bool) envfree;
    function minRate(address, address, address) external returns (uint256) envfree;
    function hasOpenMarkets(address, address, address) external returns (bool) envfree;
    function hasOpenFloor(address, address) external returns (bool) envfree;
    function cap(address, address, address) external returns (MortiseGate.Cap) envfree;
    function isFamily(address, address) external returns (bool) envfree;
    function selectorOf(bytes) external returns (bytes4) envfree;
    function addressArgOf(bytes, uint256) external returns (address) envfree;
    function firstIndex(address[], address) external returns (uint256) envfree;

    function vh.moduleInstalled(uint256, address) external returns (bool) envfree;
    function vh.safeModule(address) external returns (bool) envfree;
    function vh.guard() external returns (address) envfree;
    function rh.ruleCount() external returns (uint256) envfree;
    function rh.ruleTarget(uint256) external returns (address) envfree;
    function rh.ruleSelector(uint256) external returns (bytes4) envfree;

    function _.isModuleInstalled(uint256, address, bytes) external => DISPATCHER(true);
    function _.isModuleEnabled(address) external => DISPATCHER(true);
    function _.getStorageAt(uint256, uint256) external => DISPATCHER(true);
    function _.rules() external => DISPATCHER(true);

    // Allowances are fixed per (token, owner, spender) within a rule, so what the Gate reads is what the
    // spec checks.
    function _.allowance(address owner, address spender) external
        => erc20Allowance(calledContract, owner, spender) expect uint256;
    function _.allowance(address owner, address token, address spender) external
        => permit2Allowance(owner, token, spender) expect (uint160, uint48, uint48);
}

ghost erc20Allowance(address, address, address) returns uint256;
ghost permit2Amount(address, address, address) returns uint160;

function permit2Allowance(address owner, address token, address spender) returns (uint160, uint48, uint48) {
    uint48 expiration;
    uint48 nonce;
    return (permit2Amount(owner, token, spender), expiration, nonce);
}

definition SAFE7579_ADDR() returns address = 0x7579d6Dd6F1e9F57729a59049174ed6Fd7fC0003;
definition ENTRY_POINT_ADDR() returns address = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
definition PERMIT2_ADDR() returns address = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
definition ERC20_APPROVE() returns bytes4 = to_bytes4(0x095ea7b3);
definition PERMIT2_APPROVE() returns bytes4 = to_bytes4(0x87517c45);
definition ANY_TOKEN() returns address = 0;
definition ANY_FAMILY_VAULT() returns address = 1;

definition isAction(method f) returns bool =
    f.selector == sig:execute(address, MortiseGate.Action[]).selector
    || f.selector == sig:trigger(address, address).selector;

function listed(address[] list, address item) returns bool {
    return firstIndex(list, item) < list.length;
}

function ruleAllows(uint256 j, address vault, address[] tokens, address target, bytes4 sel) returns bool {
    if (j >= rh.ruleCount() || rh.ruleSelector(j) != sel) {
        return false;
    }
    address ruleTarget = rh.ruleTarget(j);
    if (ruleTarget == ANY_TOKEN()) {
        return listed(tokens, target);
    }
    if (ruleTarget == ANY_FAMILY_VAULT()) {
        return vault != target && isFamily(vault, target);
    }
    return ruleTarget == target;
}

/// No call can change the settings of a vault other than the caller: not the agents and their times,
/// modules, adapter access, markets, price floors, open markets and open floors, cap limits and periods,
/// pause state and pauser, not the install state or epoch. The one exception is the vault's pauser, which
/// can pause it and nothing else.
/// External calls made by execute and trigger are assumed not to reenter the Gate; a contract they call can
/// still change its own settings, as it can at any other time.
rule onlyTheVaultChangesItsSettings(method f, env e, calldataarg args, address v, address a, address b,
    address c, bytes32 m) filtered { f -> f.contract == currentContract }
{
    require(e.msg.sender != v, "the rule is about a vault other than the caller");

    bool installedBefore = installed(v);
    uint256 epochBefore = epoch(v);
    uint64 untilBefore = agentUntil(v, a);
    bool pausedBefore = isPaused(v);
    address pauserBefore = pauser(v);
    bool moduleBefore = isModule(v, a);
    bool canUseBefore = canUse(v, a, b);
    bool marketBefore = isMarket(v, a, m);
    uint256 rateBefore = minRate(v, a, b);
    bool openMarketsBefore = hasOpenMarkets(v, a, b);
    bool openFloorBefore = hasOpenFloor(v, a);
    MortiseGate.Cap capBefore = cap(v, a, c);

    f(e, args);

    MortiseGate.Cap capAfter = cap(v, a, c);
    assert installed(v) == installedBefore;
    assert epoch(v) == epochBefore;
    assert agentUntil(v, a) == untilBefore;
    assert pauser(v) == pauserBefore;
    assert isPaused(v) == pausedBefore || (isPaused(v) && pauserBefore != 0 && e.msg.sender == pauserBefore);
    assert isModule(v, a) == moduleBefore;
    assert canUse(v, a, b) == canUseBefore;
    assert isMarket(v, a, m) == marketBefore;
    assert minRate(v, a, b) == rateBefore;
    assert hasOpenMarkets(v, a, b) == openMarketsBefore;
    assert hasOpenFloor(v, a) == openFloorBefore;
    assert capAfter.limit == capBefore.limit;
    assert capAfter.period == capBefore.period;
}

/// A link records the parent's epoch at acceptance, and epochs only grow. execute and trigger are covered
/// by actionsKeepFamilyLinks below.
invariant linkNeverAheadOfItsParent(address c)
    parentVault(c) != 0 => parentEpoch(c) <= epoch(parentVault(c))
    filtered { f -> f.contract == currentContract && !isAction(f) }

/// The Gate's own code in execute and trigger never writes a family link or an epoch, so actions keep
/// linkNeverAheadOfItsParent. External calls are assumed not to reenter the Gate; a reentrant call can only
/// reach methods the invariant already covers.
rule actionsKeepFamilyLinks(method f, env e, calldataarg args, address c, address v)
    filtered { f -> f.contract == currentContract && isAction(f) }
{
    address parentBefore = parentVault(c);
    uint256 linkedAtBefore = parentEpoch(c);
    uint256 epochBefore = epoch(v);

    f(e, args);

    assert parentVault(c) == parentBefore;
    assert parentEpoch(c) == linkedAtBefore;
    assert epoch(v) == epochBefore;
}

/// Once a vault removes the Gate, alone or followed by a new install, no vault is family with it and its
/// children are no longer family with each other.
rule removingTheGateEndsTheFamily(env e, bytes data, bool reinstall, address a, address b) {
    address p = e.msg.sender;
    require(p != 0, "address zero sends no calls");
    requireInvariant linkNeverAheadOfItsParent(a);
    requireInvariant linkNeverAheadOfItsParent(b);
    bool siblings = a != b && parentVault(a) == p && parentVault(b) == p;

    onUninstall(e, data);
    if (reinstall) {
        onInstall(e, data);
    }

    assert a != p => !isFamily(a, p) && !isFamily(p, a);
    assert siblings => !isFamily(a, b);
}

/// address(0) is never a family vault.
rule zeroIsNeverFamily(address a) {
    assert !isFamily(a, 0) && !isFamily(0, a);
}

/// A call passes the Gate only if it targets none of: the vault, the Gate, address zero, Safe7579, the
/// EntryPoint, a validator, executor, hook or pre-validation hook of the vault, a Safe module or the guard
/// of the vault; has empty call data or a nonzero selector; carries ETH only when ETH is declared; and
/// matches one of the adapter's rules.
rule callPassesOnlyIfAllowed(env e, address vault, address adapter, address[] tokens, address target,
    uint256 value, bytes data)
{
    checkOneCall(e, vault, adapter, tokens, target, value, data);

    bytes4 sel = selectorOf(data);
    assert target != vault;
    assert target != currentContract;
    assert target != 0;
    assert target != SAFE7579_ADDR();
    assert target != ENTRY_POINT_ADDR();
    assert !vh.moduleInstalled(1, target);
    assert !vh.moduleInstalled(2, target);
    assert !vh.moduleInstalled(4, target);
    assert !vh.moduleInstalled(8, target);
    assert !vh.moduleInstalled(9, target);
    assert !vh.safeModule(target);
    assert target != vh.guard();
    assert data.length == 0 || (data.length >= 4 && sel != to_bytes4(0));
    assert value != 0 => listed(tokens, 0);
    assert ruleAllows(0, vault, tokens, target, sel) || ruleAllows(1, vault, tokens, target, sel)
        || ruleAllows(2, vault, tokens, target, sel);
}

/// After an ERC-20 approve or a Permit2 approve, the action passes only if that allowance is back to zero.
rule approvalsAreSpent(env e, address vault, address target, bytes data) {
    checkOneApproval(e, vault, target, data);

    bytes4 sel = selectorOf(data);
    assert sel == ERC20_APPROVE() => erc20Allowance(target, vault, addressArgOf(data, 0)) == 0;
    assert target == PERMIT2_ADDR() && sel == PERMIT2_APPROVE()
        => permit2Amount(vault, addressArgOf(data, 0), addressArgOf(data, 1)) == 0;
}

/// A spend is added to the actor's window (a new window starts from zero), and a spend that would pass
/// the limit reverts.
rule chargeStaysWithinLimit(env e, address vault, address actor, address token, uint256 amount) {
    MortiseGate.Cap before = cap(vault, actor, token);
    bool reset = to_mathint(e.block.timestamp) >= before.windowStart + before.period;
    mathint expected = (reset ? 0 : before.used) + amount;

    charge@withrevert(e, vault, actor, token, amount);
    bool reverted = lastReverted;

    MortiseGate.Cap after = cap(vault, actor, token);
    assert expected > to_mathint(before.limit) => reverted;
    assert !reverted => after.used == expected && after.limit == before.limit && after.period == before.period;
    assert !reverted && reset => after.windowStart == e.block.timestamp;
    assert !reverted && !reset => after.windowStart == before.windowStart;
}

/// A swap passes only if the vault spent swapIn, received swapOut, and either a floor is set for the pair
/// and received >= spent * floor / 1e36, or the actor has an open floor and the pair has no rate either way.
rule swapMeetsTheFloor(env e, address vault, address actor, address[] tokens, address swapIn, address swapOut,
    uint256[] before, uint256[] afterward)
{
    require(before.length == tokens.length && afterward.length == tokens.length,
        "execute reads one balance per declared token before and after the calls");

    require(installed(vault), "execute and trigger run only for a vault with the Gate installed");

    checkSwap(e, vault, actor, tokens, swapIn, swapOut, before, afterward);

    uint256 i = firstIndex(tokens, swapIn);
    uint256 o = firstIndex(tokens, swapOut);
    assert i < tokens.length && o < tokens.length;
    mathint spent = before[i] - afterward[i];
    mathint received = afterward[o] - before[o];
    uint256 rate = minRate(vault, swapIn, swapOut);
    assert i != o;
    assert rate != 0 || (hasOpenFloor(vault, actor) && minRate(vault, swapOut, swapIn) == 0);
    assert spent > 0 && received > 0;
    assert received * 1000000000000000000000000000000000000 >= spent * rate;
}
