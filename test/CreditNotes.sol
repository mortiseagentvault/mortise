// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MortiseCreditPool} from "../src/MortiseCreditPool.sol";

/// @notice A credit pool and three notes of it, with every state the proof program took them through, signed by an
/// independent SLH-DSA implementation (tools/credit/fixture.mjs). The notes of alice, bob and a vault hold 25 USDG
/// each; their four sessions cost 0.70 USDG and a few millionths, a whole cap, nothing and 1.35 USDG.
abstract contract CreditNotes is Test {
    // In the order vm.parseJson reads an object: by name.
    struct Signed {
        uint256 amount;
        bytes32 blind;
        bytes closeSignature;
        uint256 cost;
        bytes32 current;
        bytes32 next;
        bytes32 secret;
        bytes signature;
        bytes32 signed;
    }

    struct Fixture {
        bytes32 leaf;
        bytes32 start;
        Signed[] states;
    }

    address internal constant TOKEN = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant TOKEN_IMPL = 0x68184C449E1a8f34fA18d289737129FD27B66f8F;
    address internal constant SLH_DSA = 0x69f2f5a002ACF42e49c2e3A785576ba1c4A6A4b3;
    uint64 internal constant AMOUNT = 25e6;
    uint64 internal constant CAP = 2e6;
    uint64 internal constant LIMIT = 100e6;
    uint48 internal constant TERM = 30 days;
    uint48 internal constant WINDOW = 3 days;
    uint256 internal constant START_TIME = 1_800_000_000;
    // The last state of each note.
    uint256 internal constant LAST = 4;

    MortiseCreditPool internal pool;
    address internal server = makeAddr("server");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address[] internal owners;
    string internal json;

    /// @dev The fixture binds the chain id and this address.
    function _deployPool() internal {
        json = vm.readFile("test/fixtures/credit.json");
        address at = makeAddr("credit pool");
        bytes32 key = vm.parseJsonBytes32(json, ".signingKey");
        deployCodeTo(
            "MortiseCreditPool.sol:MortiseCreditPool",
            abi.encode(TOKEN, SLH_DSA, server, key, keccak256("proof key"), CAP, LIMIT, TERM, WINDOW),
            at
        );
        pool = MortiseCreditPool(at);
        assertEq(pool.DOMAIN(), vm.parseJsonBytes32(json, ".domain"), "the fixture's pool");
    }

    function _fixture(uint256 index) internal view returns (Fixture memory) {
        return abi.decode(vm.parseJson(json, string.concat(".notes[", vm.toString(index), "]")), (Fixture));
    }

    function _state(Signed memory s) internal pure returns (MortiseCreditPool.State memory) {
        return MortiseCreditPool.State(uint64(s.amount), uint64(s.cost), s.blind, s.current, s.next);
    }

    function _left(Signed memory s) internal pure returns (uint64) {
        return uint64(s.amount - s.cost);
    }

    function _deposit(address owner, uint256 index) internal {
        deal(TOKEN, owner, AMOUNT);
        vm.startPrank(owner);
        IERC20(TOKEN).approve(address(pool), AMOUNT);
        assertEq(pool.deposit(AMOUNT, _fixture(index).start), index, "its index");
        vm.stopPrank();
    }

    function _balance(address who) internal view returns (uint256) {
        return IERC20(TOKEN).balanceOf(who);
    }
}

/// @notice The same, off chain: USDG and the SLH-DSA verifier run the code they have on Robinhood Chain.
abstract contract CreditPoolLocal is CreditNotes {
    function setUp() public virtual {
        vm.chainId(4663);
        vm.warp(START_TIME);
        vm.etch(TOKEN, vm.parseBytes(vm.readFile("test/fixtures/live/usdg-proxy.hex")));
        vm.etch(TOKEN_IMPL, vm.parseBytes(vm.readFile("test/fixtures/live/usdg-impl.hex")));
        vm.etch(SLH_DSA, vm.parseBytes(vm.readFile("test/fixtures/live/slh-dsa-128s.hex")));
        // The ERC-1967 implementation slot.
        vm.store(
            TOKEN,
            0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc,
            bytes32(uint256(uint160(TOKEN_IMPL)))
        );
        _deployPool();
        owners = [alice, bob, makeAddr("a vault")];
    }
}
